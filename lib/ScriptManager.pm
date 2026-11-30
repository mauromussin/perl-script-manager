package ScriptManager;
use Mojo::Base 'Mojolicious', -signatures;

use Log::Any::Adapter;
use Mojo::File 'path';
use Mojo::Pg;
use Mojo::Pg::Migrations;
use Mojo::Util 'decode';
use ScriptManager::Repository::Executions;
use ScriptManager::Service::ExecutionService;
use ScriptManager::Service::ProcedureRegistry;
use ScriptManager::Service::ProcessRunner;
use YAML::PP;

our $VERSION = '0.1.0';

my $MIGRATION_LOCK = 872340;

my %DEFAULTS = (
    log_level => 'info',
    debug_operations => 0,
    base_path => '/',
    paths     => {
        input_dir       => 'var/input',
        output_dir      => 'var/output',
        log_dir         => 'var/logs',
        procedures_file => 'config/procedures.yml',
    },
    database                 => {url => undef, schema => undef},
    secret                   => undef,
    retention_days           => 30,
    page_size                => 25,
    max_process_output_bytes => 1_048_576,
    # name => absolute path of programs ProcessRunner may execute
    process_commands => {},
);

sub _build_info ($directory) {
    my %info;
    for my $field (qw(commit message)) {
        my $file = $directory->child($field);
        next unless -e $file;
        my $value = decode('UTF-8', $file->slurp);
        $value =~ s/\s+\z//;
        $info{$field} = $value if length $value;
    }
    return \%info;
}

sub startup ($self) {
    my $config = $self->_load_config;
    $self->config($config);

    die "SCRIPT_MANAGER_SECRET non impostata\n" if $self->mode eq 'production' && !$config->{secret};
    $self->secrets([$config->{secret} // 'dev-only-insecure-secret']);
    $self->max_request_size(1_048_576);
    $self->log->level($config->{log_level} eq 'debug' ? 'debug' : 'info');
    Log::Any::Adapter->set('Stderr', log_level => $config->{log_level});

    my $url = $config->{database}{url} // die "DATABASE_URL non impostata\n";
    my $pg  = Mojo::Pg->new($url);
    $pg->search_path([$config->{database}{schema}]) if $config->{database}{schema};

    $self->plugin(Minion => {Pg => $url});
    $self->minion->backend->pg->search_path([$config->{database}{schema}]) if $config->{database}{schema};

    my $output_root = $self->_dir($config->{paths}{output_dir})->make_path;
    my $registry    = ScriptManager::Service::ProcedureRegistry->new(file => $self->_dir($config->{paths}{procedures_file}))->load;
    my $repo        = ScriptManager::Repository::Executions->new(pg => $pg);

    $self->_migrate($url, $pg, $repo, $registry);

    my $service = ScriptManager::Service::ExecutionService->new(
        repo           => $repo,
        registry       => $registry,
        minion         => $self->minion,
        output_root    => $output_root,
        retention_days => $config->{retention_days},
        debug_operations => $config->{debug_operations},
        process_runner => ScriptManager::Service::ProcessRunner->new(
            allowed          => $config->{process_commands},
            max_output_bytes => $config->{max_process_output_bytes},
        ),
    )->register_tasks;

    $self->helper(pg                => sub ($c) { $pg });
    $self->helper(repo              => sub ($c) { $repo });
    $self->helper(registry          => sub ($c) { $registry });
    $self->helper(execution_service => sub ($c) { $service });
    $self->helper(output_root       => sub ($c) { $output_root });
    $self->helper(app_url => sub ($c, @args) {
        my $url = $c->url_for(@args);
        my $base_path = $c->config->{base_path};
        return $url if $base_path eq '/';

        my $path = $url->path->to_string;
        $path = "/$path" unless $path =~ m{\A/};
        return $url if $path eq $base_path || index($path, "$base_path/") == 0;
        $url->path($path eq '/' ? "$base_path/" : $base_path . $path);
        return $url;
    });
    my $build_info = _build_info($self->home->child('build-info'));
    $self->helper(build_info        => sub ($c) { $build_info });
    $self->helper(current_user => sub ($c) {
        my $user = $c->req->headers->header('Remote-User') // '';
        $user =~ s/\A\s+|\s+\z//g;
        return length $user ? $user : undef;
    });
    $self->helper(authenticated_user => sub ($c) {
        my $user = $c->current_user;
        return $user if defined $user;
        $c->app->log->error('Header Remote-User assente: impossibile attribuire la richiesta');
        $c->render(text => 'Identità utente non disponibile', status => 401);
        return;
    });
    $self->helper(is_final     => sub ($c, $status) { scalar grep { $_ eq $status } qw(completed failed cancelled timed_out) });

    $self->hook(before_dispatch => sub ($c) {
        $service->reconcile_interrupted
            if $c->req->url->path->to_string =~ m{\A/(?:(?:api/)?executions(?:/|\z)|cruscotto(?:-correlazioni)?\z)};
    });

    $self->hook(after_dispatch => sub ($c) {
        my $h = $c->res->headers;
        $h->header('X-Content-Type-Options' => 'nosniff');
        $h->header('X-Frame-Options'        => 'DENY');
        $h->header('Referrer-Policy'        => 'same-origin');
        $h->header('Content-Security-Policy' => "default-src 'self'; frame-ancestors 'none'")
            unless $h->header('Content-Security-Policy');
    });

    $self->_routes;
    return;
}

sub _routes ($self) {
    my $r = $self->routes->namespaces(['ScriptManager::Controller']);

    $r->get('/healthz')->to('catalog#health');
    $r->get('/')->to('catalog#index')->name('catalog');
    $r->get('/cruscotto')->to('dashboard#index')->name('dashboard');
    $r->get('/cruscotto-correlazioni')->to('dashboard#correlations')->name('correlations_dashboard');
    $r->get('/cruscotto-correlazioni/elimina')->to('dashboard#correlation_delete_preview')
        ->name('correlation_delete_preview');
    $r->post('/cruscotto-correlazioni/elimina')->to('dashboard#correlation_delete')
        ->name('correlation_delete');
    $r->get('/procedures/<code>')->to('catalog#show')->name('procedure');
    $r->post('/procedures/<code>/run')->to('executions#create')->name('procedure_run');
    $r->post('/procedures/correla_eventi_cmp/prepare')->to('catalog#prepare_correlation')
        ->name('correlation_prepare');
    $r->post('/procedures/calcola_laeq/prepare')->to('catalog#prepare_laeq')->name('laeq_prepare');
    $r->get('/executions')->to('executions#index')->name('executions');
    $r->get('/executions/<id>')->to('executions#show')->name('execution');
    $r->post('/executions/<id>/cancel')->to('executions#cancel')->name('execution_cancel');
    $r->post('/executions/<id>/confirm-duplicate')
        ->to('executions#confirm_queued_duplicate')->name('execution_confirm_duplicate');
    $r->post('/executions/<id>/retry-without-timeout')
        ->to('executions#retry_without_timeout')->name('execution_timeout_bypass');
    $r->get('/executions/<id>/correlation-results')
        ->to('executions#correlation_results')->name('correlation_results');
    $r->post('/executions/<id>/correlation-activate')
        ->to('executions#correlation_activate')->name('correlation_activate');
    $r->get('/executions/<id>/artifacts/<artifact_id>')->to('executions#download')->name('artifact');

    $r->get('/api/procedures')->to('api#procedures');
    $r->post('/api/procedures/<code>/executions')->to('api#create');
    $r->get('/api/executions/<id>')->to('api#status');
    return;
}

# Precedence: defaults < config/application.yml < environment < config passed to the constructor.
sub _load_config ($self) {
    my %config = %{_merge({}, \%DEFAULTS)};
    my $file   = $self->home->child('config', 'application.yml');
    %config = %{_merge(\%config, YAML::PP->new->load_file("$file") // {})} if -f $file;

    my %env;
    $env{base_path} = $ENV{APP_BASE_PATH} if defined $ENV{APP_BASE_PATH};
    $env{database}{url}    = $ENV{DATABASE_URL} if $ENV{DATABASE_URL};
    $env{database}{schema} = $ENV{SCRIPT_MANAGER_DATABASE_SCHEMA} if $ENV{SCRIPT_MANAGER_DATABASE_SCHEMA};
    $env{secret}   = $ENV{SCRIPT_MANAGER_SECRET} if $ENV{SCRIPT_MANAGER_SECRET};
    if (defined $ENV{SCRIPT_MANAGER_DEBUG_OPERATIONS}) {
        die "SCRIPT_MANAGER_DEBUG_OPERATIONS deve essere 0 o 1\n"
            unless $ENV{SCRIPT_MANAGER_DEBUG_OPERATIONS} =~ /\A[01]\z/;
        $env{debug_operations} = 0 + $ENV{SCRIPT_MANAGER_DEBUG_OPERATIONS};
    }
    %config = %{_merge(\%config, \%env)};

    my $merged = _merge(\%config, $self->config);
    $merged->{base_path} = _normalize_base_path($merged->{base_path});
    return $merged;
}

sub _normalize_base_path ($base_path) {
    $base_path = '/' unless defined $base_path && length $base_path;
    die "APP_BASE_PATH deve essere un percorso assoluto senza query o fragment\n"
        unless $base_path =~ m{\A/} && $base_path !~ m{[?#\\\s]};

    $base_path =~ s{/+}{/}g;
    $base_path =~ s{/\z}{} unless $base_path eq '/';
    die "APP_BASE_PATH contiene un segmento non valido\n"
        unless $base_path =~ m{\A/(?:[A-Za-z0-9._~-]+(?:/[A-Za-z0-9._~-]+)*)?\z}
        && !grep { $_ eq '.' || $_ eq '..' } split m{/}, $base_path;
    return $base_path;
}

sub _merge ($base, $over) {
    my %out = %$base;
    for my $key (keys %$over) {
        $out{$key}
            = ref $over->{$key} eq 'HASH' && ref $out{$key} eq 'HASH'
            ? _merge($out{$key}, $over->{$key})
            : $over->{$key};
    }
    return \%out;
}

sub _dir ($self, $p) {
    my $path = path($p);
    return $path->is_abs ? $path : $self->home->child(split m{/}, $p);
}

# Serialized across processes: app and worker start together.
sub _migrate ($self, $url, $pg, $repo, $registry) {
    my $lock = Mojo::Pg->new($url)->db;
    $lock->query('select pg_advisory_lock(?)', $MIGRATION_LOCK);
    eval {
        $self->minion->backend->pg->db->query('select 1');    # runs Minion migrations
        Mojo::Pg::Migrations->new(pg => $pg)->name('script_manager')
            ->from_file($self->home->child('migrations', 'script_manager.sql')->to_string)->migrate;
        $repo->sync_procedures($registry->all);
        1;
    } or do {
        my $err = $@;
        $lock->query('select pg_advisory_unlock(?)', $MIGRATION_LOCK);
        die $err;
    };
    $lock->query('select pg_advisory_unlock(?)', $MIGRATION_LOCK);
    return;
}

1;
