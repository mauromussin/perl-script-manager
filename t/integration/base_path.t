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
    $t->get_ok(strip_base_path($base_path, $stylesheet_url))->status_is(200)
        ->header_like('Content-Type' => qr{text/css});

    $t->get_ok('/procedures/test_sum')->status_is(200);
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

    $t->get_ok('/api/procedures')->status_is(200)->json_has('/procedures/0/code');
}

done_testing;
