use Mojo::Base -strict, -signatures;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use TestHelper;
use Mojo::URL;

plan skip_all => 'TEST_ONLINE non impostata' unless TestHelper::online();

sub app_with_base_path ($base_path) {
    local $ENV{APP_BASE_PATH} = $base_path;
    return TestHelper::mojo();
}

sub strip_base_path ($base_path, $path) {
    return $path if $base_path eq '/';
    $path =~ s/\A\Q$base_path\E(?=\/|\z)// or die "URL senza prefisso: $path";
    return length $path ? $path : '/';
}

sub check_page_urls ($t, $base_path) {
    for my $element ($t->tx->res->dom->find('[href], [action], [src]')->each) {
        for my $attribute (qw(href action src)) {
            my $value = $element->attr($attribute);
            next unless defined $value;
            my $url = Mojo::URL->new($value);
            ok !$url->is_abs && !defined $url->host, "$attribute interno: $value";
            my $path = $url->path->to_string;
            like $path, qr{\A/(?!/)}, "$attribute assoluto rispetto alla radice";
            unlike $path, qr{//|\\|\s}, "$attribute senza separatori non validi";
            if ($base_path ne '/') {
                like $path, qr{\A\Q$base_path\E(?:/|\z)}, "$attribute con prefisso";
                unlike $path, qr{\A\Q$base_path$base_path\E(?:/|\z)},
                    "$attribute senza prefisso duplicato";
            }
        }
    }
}

subtest 'base path predefinito' => sub {
    local $ENV{APP_BASE_PATH};
    my $t = TestHelper::mojo();
    exercise_base_path($t, '/');
};

subtest 'base path configurato e normalizzazione' => sub {
    my $t = app_with_base_path('/perl');
    is ScriptManager::_normalize_base_path('//perl///'), '/perl', 'slash ripetuti normalizzati';
    exercise_base_path($t, '/perl');
};

sub exercise_base_path ($t, $base_path) {
    is $t->app->config->{base_path}, $base_path, 'base path configurato';

    $t->get_ok('/')->status_is(200);
    check_page_urls($t, $base_path);
    my $dom = $t->tx->res->dom;
    my $catalog_url = $dom->at('a.brand')->attr('href');
    my $procedure_url = $dom->at('nav a')->attr('href');
    my $executions_url = $dom->at('nav a[href$="executions"]')->attr('href');
    my $stylesheet_url = $dom->at('link[rel=stylesheet]')->attr('href');
    my $expected_catalog_url = $base_path eq '/' ? '/' : "$base_path/";
    is $catalog_url, $expected_catalog_url, 'link brand alla route catalogo';
    is $procedure_url, $expected_catalog_url, 'link Procedure alla route catalogo';
    is $executions_url, $base_path . ($base_path eq '/' ? 'executions' : '/executions'), 'link navigazione';
    is $stylesheet_url, $base_path . ($base_path eq '/' ? 'style.css' : '/style.css'), 'URL CSS';
    unlike $t->tx->res->body, qr{\Q$base_path$base_path\E}, 'nessun prefisso duplicato'
        if $base_path ne '/';

    $t->get_ok(strip_base_path($base_path, $catalog_url))->status_is(200);
    $t->get_ok(strip_base_path($base_path, $executions_url))->status_is(200);
    check_page_urls($t, $base_path);
    $t->get_ok(strip_base_path($base_path, $stylesheet_url))->status_is(200)
        ->header_like('Content-Type' => qr{text/css});

    $t->get_ok('/procedures/test_sum')->status_is(200);
    check_page_urls($t, $base_path);
    my $form_action = $t->tx->res->dom->at('form')->attr('action');
    is $form_action, $base_path . ($base_path eq '/' ? 'procedures/test_sum/run' : '/procedures/test_sum/run'),
        'form usa il base path';
    my $csrf = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
    $t->post_ok(strip_base_path($base_path, $form_action) => form => {
        csrf_token => $csrf,
        a          => 1,
        b          => 2,
    })->status_is(302);

    my $location = $t->tx->res->headers->location;
    my $redirect_path = Mojo::URL->new($location)->path->to_string;
    like $redirect_path, qr{\A\Q$base_path\E(?:/|$)}, 'redirect usa il base path'
        if $base_path ne '/';
    like $redirect_path, qr{\A/executions/[0-9a-f-]+\z}, 'redirect interno senza prefisso'
        if $base_path eq '/';
    unlike $redirect_path, qr{\Q$base_path$base_path\E}, 'redirect senza prefisso duplicato'
        if $base_path ne '/';
    $t->get_ok(strip_base_path($base_path, $redirect_path))->status_is(200)
        ->content_like(qr/completed/);
    check_page_urls($t, $base_path);

    $t->post_ok(strip_base_path($base_path, $form_action) => form => {
        csrf_token => $csrf, a => 1, b => 2,
    })->status_is(409);
    check_page_urls($t, $base_path);
    is $t->tx->res->dom->at('form')->attr('action'), $form_action,
        'conferma duplicato mantiene URL della procedura';

    local $ENV{MYSQL_HOST} = 'mysql.test';
    local $ENV{MYSQL_PORT} = 3306;
    my $repo = $t->app->repo;
    my %execution = (
        procedure_code => 'valida_battute', requested_by => 'test',
        queue_target => 'mysql.test:3306:base_path_test',
        parameters => {database => 'base_path_test'},
    );
    my $completed = $repo->create_execution(%execution);
    $repo->mark_finished($completed, status => 'completed');
    my $source = $repo->create_execution(%execution);
    $repo->mark_finished($source, status => 'failed', error_code => 'timeout_estimate');
    $t->get_ok("/executions/$source")->status_is(200);
    check_page_urls($t, $base_path);
    my $retry_action = $t->tx->res->dom->at('form')->attr('action');
    my $prefix = $base_path eq '/' ? '' : $base_path;
    is $retry_action, "$prefix/executions/$source/retry-without-timeout",
        'URL ripetizione senza timeout';
    $csrf = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
    $t->post_ok(strip_base_path($base_path, $retry_action) => form => {
        csrf_token => $csrf, confirm_timeout_bypass => 1,
    })->status_is(409);
    check_page_urls($t, $base_path);
    my $confirmation_form = $t->tx->res->dom->at('form');
    is $confirmation_form->attr('action'), $retry_action,
        'conferma duplicato mantiene URL ripetizione senza timeout';
    my %confirmation;
    for my $input ($confirmation_form->find('input[name]')->each) {
        $confirmation{$input->attr('name')} = $input->attr('value');
    }
    $confirmation{confirm_duplicate} = 1;
    $t->post_ok(strip_base_path($base_path, $confirmation_form->attr('action'))
        => form => \%confirmation)->status_is(302);
    my $retry_path = Mojo::URL->new($t->tx->res->headers->location)->path->to_string;
    like $retry_path, qr{\A\Q$prefix\E/executions/[0-9a-f-]{36}\z},
        'redirect della conferma con prefisso corretto';
    my ($retry_id) = $retry_path =~ m{/executions/([0-9a-f-]{36})\z};
    ok $repo->get_execution($retry_id)->{timeout_bypassed},
        'conferma mantiene disattivazione timeout';
    $t->get_ok(strip_base_path($base_path, $retry_path))->status_is(200);
    check_page_urls($t, $base_path);
    $t->app->execution_service->cancel($retry_id);

    $t->get_ok('/api/procedures')->status_is(200)->json_has('/procedures/0/code');
}

done_testing;
