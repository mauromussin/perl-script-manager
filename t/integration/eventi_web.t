use Mojo::Base -strict, -signatures;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use TestHelper;
use ScriptManager::Service::EventiCMP;

plan skip_all => 'TEST_ONLINE non impostata' unless TestHelper::online();
local $ENV{MYSQL_HOST} = 'mysql.example.invalid';
local $ENV{MYSQL_PORT} = 3306;
my $t = TestHelper::mojo();
my $sha = 'a' x 64;
my $with_suspect = 0;
{
    package EventiWebDB;
    sub disconnect { 1 }
}

{
    no warnings qw(redefine once);
    local *ScriptManager::Service::EventiCMP::preview = sub ($self, $database, $airport) {
        is $database, 'radar_test', 'database passato al servizio';
        is $airport, 'LIMC', 'aeroporto passato al servizio';
        return {
            files => [{name => 'nested/primo.txt', sha256 => $sha}, {name => 'secondo.txt', sha256 => $sha}],
            stations => [{row_id => 1, c_cab => 227, nome => 'Prima', aeroporto => 'LIMC'},
                {row_id => 3, c_cab => 229, nome => 'Altra', aeroporto => undef}],
        };
    };
    local *ScriptManager::Service::EventiCMP::prepare_import = sub ($self, $params, $ctx = undef) {
        my $events = $with_suspect ? [{
            line => 3, values => ['2025-05-25 11:55:44', 11, 90, 91, 100, 101, 114],
            source => ['2025-05-25 11:55:44', '10.5', '9', '1', '90', '91', '100', '101', '114', '40']
        }] : [];
        my @input = map {
            my ($name) = $_->{file} =~ /\A(.+):[a-f0-9]{64}\z/;
            my ($id, $code) = split /:/, $_->{station};
            {name => $name, sha256 => $sha, station => $code, station_id => $id,
                station_name => $id == 1 ? 'Prima' : 'Altra', events => $events}
        } @{$params->{imports}};
        return (bless({}, 'EventiWebDB'), \@input);
    };
    $t->get_ok('/procedures/carica_eventi_cmp')->status_is(200)
        ->element_exists('input[name=database]')->element_exists_not('select[name=station_0]');
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC')->status_is(200)
        ->element_exists('input[name=file_0][value="nested/primo.txt:' . $sha . '"]')
        ->element_exists('input[name=file_1][value="secondo.txt:' . $sha . '"]')
        ->element_exists('input[name=selected_file][value="0"][checked]')
        ->element_exists('input[name=selected_file][value="1"][checked]')
        ->element_exists('select[name=station_0] option[value="3:229"]')
        ->element_exists('input[name=date_from_0]')
        ->element_exists('input[name=date_to_1]')
        ->content_like(qr/Prima \(codice 227\)/)
        ->content_like(qr/aeroporto non associato/);
    my $token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => {
        csrf_token => $token, database => 'radar_test', airport => 'LIMC',
    })->status_is(422);
    $t->post_ok('/api/procedures/carica_eventi_cmp/executions' => json => {
        database => 'radar_test', airport => 'LIMC',
        files => ['nested/primo.txt', 'secondo.txt'], hashes => [$sha, $sha], stations => ['1:227', '3:229'],
    })->status_is(422);
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => {
        csrf_token => $token, database => 'radar_test', airport => 'LIMC',
        selected_file => ['0'], file_0 => "nested/primo.txt:$sha", station_0 => '1:227',
        filter_0 => 1, date_from_0 => '2025-05-25',
    })->status_is(422)
        ->element_exists('input[name=selected_file][value="0"][checked]')
        ->element_exists_not('input[name=selected_file][value="1"][checked]')
        ->element_exists('input[name=filter_0][checked]');
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => {
        csrf_token => $token, database => 'radar_test', airport => 'LIMC',
        selected_file => ['0'], file_0 => "nested/primo.txt:$sha", station_0 => '1:227',
        filter_0 => 1, date_from_0 => '2025-05-25', date_to_0 => '2025-05-25',
        file_1 => "secondo.txt:$sha", station_1 => '', filter_1 => 1,
    })->status_is(302);
    my ($id) = $t->tx->res->headers->location =~ m{/executions/([^/]+)};
    my $execution = $t->app->repo->get_execution($id);
    is_deeply $execution->{parameters}{imports}, [{
        file => "nested/primo.txt:$sha", station => '1:227',
        date_from => '2025-05-25', date_to => '2025-05-25',
    }], 'conserva solo il file selezionato con stazione e periodo';

    $with_suspect = 1;
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC')->status_is(200);
    $token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
    my %form = (csrf_token => $token, database => 'radar_test', airport => 'LIMC',
        selected_file => ['0', '1'], file_0 => "nested/primo.txt:$sha", station_0 => '1:227',
        file_1 => "secondo.txt:$sha", station_1 => '3:229',
        filter_1 => 1, date_from_1 => '2025-05-25', date_to_1 => '2025-05-26');
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => {
        %form, review_hash => 'b' x 64, confirm_calibration_review => 1, exclusions => ['0:3'],
    })->status_is(409);
    $t->post_ok('/api/procedures/carica_eventi_cmp/executions' => json => {
        database => 'radar_test', airport => 'LIMC', imports => [
            {file => $form{file_0}, station => $form{station_0}},
            {file => $form{file_1}, station => $form{station_1}}],
        review_hash => 'b' x 64,
        exclusions => ['0:3'],
    })->status_is(422);
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => \%form)->status_is(200)
        ->content_like(qr/Verifica possibili calibrazioni/)
        ->content_like(qr/10\.5/)->content_like(qr/114/)
        ->element_exists('input[name=exclusions][value="0:3"]')
        ->element_exists('input[name=exclusions][value="1:3"]')
        ->element_exists('input[name=filter_1][value="1"]')
        ->element_exists('input[name=date_to_1][value="2025-05-26"]');
    my $review_hash = $t->tx->res->dom->at('input[name=review_hash]')->attr('value');
    $token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
    $form{csrf_token} = $token;
    $form{review_hash} = $review_hash;
    $form{exclusions} = ['0:3'];
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => \%form)->status_is(409);
    $form{confirm_calibration_review} = 1;
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => \%form)->status_is(302);
    ($id) = $t->tx->res->headers->location =~ m{/executions/([^/]+)};
    $execution = $t->app->repo->get_execution($id);
    is_deeply $execution->{parameters}{exclusions}, ['0:3'], 'conserva esclusione approvata';
    is $execution->{parameters}{review_hash}, $review_hash, 'conserva impronta della revisione';
    is_deeply $execution->{parameters}{imports}, [
        {file => $form{file_0}, station => '1:227'},
        {file => $form{file_1}, station => '3:229', date_from => '2025-05-25', date_to => '2025-05-26'},
    ], 'conserva tutte le associazioni e i filtri nella revisione';
    $t->get_ok("/executions/$id")->status_is(200)->content_unlike(qr/HASH\(0x/);
    $t->app->repo->mark_finished($id, status => 'completed');
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => \%form)->status_is(409)
        ->element_exists('input[name=selected_file][value="0"]')
        ->element_exists('input[name=selected_file][value="1"]')
        ->element_exists('input[name=date_to_1][value="2025-05-26"]');
    $form{csrf_token} = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
    $form{confirm_completed_execution} = $id;
    $form{confirm_duplicate} = 1;
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => \%form)->status_is(302);
}

{
    no warnings qw(redefine once);
    my $repo = $t->app->repo;
    my $target = 'mysql.example.invalid:3306:radar_test';
    my $save = sub ($parameters, $queue_target, $status) {
        my $id = $repo->create_execution(procedure_code => 'carica_eventi_cmp', requested_by => 'test',
            parameters => $parameters, queue_target => $queue_target);
        $repo->mark_finished($id, status => $status);
    };
    $save->({airport => 'LIMC', files => ['ignora.txt', 'secondo.txt'],
        stations => ['1:227', '3:229']}, $target, 'completed');
    $save->({airport => 'LIMC', file => "nested/primo.txt:$sha", station => '1:227'}, $target, 'completed');
    $save->({airport => 'LIMC', file => "nested/primo.txt:$sha", station => '3:229'}, $target, 'failed');
    $save->({airport => 'LIMC', file => "nested/primo.txt:$sha", station => '3:229'},
        'mysql.example.invalid:3306:altro', 'completed');
    is $repo->eventi_station_default('LIMC', $target, 'nested/primo.txt'), '1:227',
        'solo ultima esecuzione completata sullo stesso target';
    is $repo->eventi_station_default('LIMC', $target, 'secondo.txt'), '3:229',
        'recupera anche associazione nel precedente formato multi-file';
    $save->({airport => 'LIMC', imports => [{file => "secondo.txt:$sha", station => '1:227'}]},
        $target, 'completed');
    is $repo->eventi_station_defaults('LIMC', $target)->{'secondo.txt'}, '1:227',
        'recupera associazione dal nuovo formato multi-file';
    is $repo->eventi_station_default('LIML', $target, 'nested/primo.txt'), undef, 'aeroporto diverso isolato';
    is $repo->eventi_station_default('LIMC', $target, 'altro.txt'), undef, 'percorso diverso isolato';
    $save->({airport => 'LIMC', file => "nested/primo.txt:$sha", station => '3:229'}, $target, 'completed');
    is $repo->eventi_station_default('LIMC', $target, 'nested/primo.txt'), '3:229',
        'associazione sostituita dopo nuova importazione completata';
    $save->({airport => 'LIMC', file => "nested/primo.txt:$sha", station => '1:227'}, $target, 'completed');

    local *ScriptManager::Service::EventiCMP::files = sub ($self) {
        return [{name => 'nested/primo.txt', sha256 => 'b' x 64},
            {name => 'secondo.txt', sha256 => $sha}];
    };
    local *ScriptManager::Service::EventiCMP::connect = sub ($self, $database) {
        return bless({}, 'EventiWebDB');
    };
    my $valid = 1;
    local *ScriptManager::Service::EventiCMP::stations = sub ($self, $db, $airport) {
        return [{row_id => 1, c_cab => $valid ? 227 : 225, nome => 'Prima', aeroporto => 'LIMC'},
            {row_id => 3, c_cab => 229, nome => 'Altra', aeroporto => undef}];
    };
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC')
        ->status_is(200)->element_exists('select[name=station_0] option[value="1:227"][selected]')
        ->element_exists('select[name=station_1] option[value="1:227"][selected]');
    $valid = 0;
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC')
        ->status_is(200)->element_exists_not('select[name=station_0] option[value="1:225"][selected]')
        ->element_exists_not('select[name=station_1] option[value="1:225"][selected]');
}

done_testing;
