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
    local *ScriptManager::Service::EventiCMP::preview = sub ($self, $database, $airport, $choice = undef) {
        is $database, 'radar_test', 'database passato al servizio';
        is $airport, 'LIMC', 'aeroporto passato al servizio';
        return {
            files => [{name => 'nested/primo.txt', sha256 => $sha}, {name => 'secondo.txt', sha256 => $sha}],
            stations => [{row_id => 1, c_cab => 227, nome => 'Prima', aeroporto => 'LIMC'},
                {row_id => 3, c_cab => 229, nome => 'Altra', aeroporto => undef}],
            selected_file => $choice,
        };
    };
    local *ScriptManager::Service::EventiCMP::prepare_import = sub ($self, $params, $ctx = undef) {
        my $events = $with_suspect ? [{
            line => 3, values => ['2025-05-25 11:55:44', 11, 90, 91, 100, 101, 114],
            source => ['2025-05-25 11:55:44', '10.5', '9', '1', '90', '91', '100', '101', '114', '40']
        }] : [];
        return (bless({}, 'EventiWebDB'), [{name => 'nested/primo.txt', sha256 => $sha,
            station => 227, station_id => 1, station_name => 'Prima', events => $events}]);
    };
    $t->get_ok('/procedures/carica_eventi_cmp')->status_is(200)
        ->element_exists('input[name=database]')->element_exists_not('select[name=station]');
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC')->status_is(200)
        ->element_exists('select[name=file] option[value="nested/primo.txt:' . $sha . '"]')
        ->element_exists('select[name=file] option[value="secondo.txt:' . $sha . '"]');
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC&file=nested%2Fprimo.txt%3A' . $sha)->status_is(200)
        ->element_exists('select[name=station] option[value="3:229"]')
        ->element_exists('input[name=date_from]')
        ->element_exists('input[name=date_to]')
        ->content_like(qr/Prima \(codice 227\)/)
        ->content_like(qr/aeroporto non associato/);
    my $token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => {
        csrf_token => $token, database => 'radar_test', airport => 'LIMC', station => '1:227',
    })->status_is(422);
    $t->post_ok('/api/procedures/carica_eventi_cmp/executions' => json => {
        database => 'radar_test', airport => 'LIMC',
        files => ['nested/primo.txt', 'secondo.txt'], hashes => [$sha, $sha], stations => ['1:227', '3:229'],
    })->status_is(422);
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => {
        csrf_token => $token, database => 'radar_test', airport => 'LIMC',
        file => "nested/primo.txt:$sha", station => '1:227', date_from => '2025-05-25',
    })->status_is(422);
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => {
        csrf_token => $token, database => 'radar_test', airport => 'LIMC',
        file => "nested/primo.txt:$sha", station => '1:227',
        date_from => '2025-05-25', date_to => '2025-05-25',
    })->status_is(302);
    my ($id) = $t->tx->res->headers->location =~ m{/executions/([^/]+)};
    my $execution = $t->app->repo->get_execution($id);
    is $execution->{parameters}{file}, "nested/primo.txt:$sha", 'conserva un file e il suo hash';
    is $execution->{parameters}{station}, '1:227', 'conserva una sola stazione';
    is $execution->{parameters}{date_from}, '2025-05-25', 'conserva la data iniziale';
    is $execution->{parameters}{date_to}, '2025-05-25', 'conserva la data finale';

    $with_suspect = 1;
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC&file=nested%2Fprimo.txt%3A' . $sha)->status_is(200);
    $token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
    my %form = (csrf_token => $token, database => 'radar_test', airport => 'LIMC',
        file => "nested/primo.txt:$sha", station => '1:227',
        date_from => '2025-05-25', date_to => '2025-05-25');
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => {
        %form, review_hash => 'b' x 64, confirm_calibration_review => 1, exclusions => ['0:3'],
    })->status_is(409);
    $t->post_ok('/api/procedures/carica_eventi_cmp/executions' => json => {
        database => 'radar_test', airport => 'LIMC', file => $form{file},
        station => $form{station}, date_from => $form{date_from}, date_to => $form{date_to}, review_hash => 'b' x 64,
        exclusions => ['0:3'],
    })->status_is(422);
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => \%form)->status_is(200)
        ->content_like(qr/Verifica possibili calibrazioni/)
        ->content_like(qr/10\.5/)->content_like(qr/114/)
        ->element_exists('input[name=exclusions][value="0:3"]');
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
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC&file=nested%2Fprimo.txt%3A' . ('b' x 64))
        ->status_is(200)->element_exists('select[name=station] option[value="1:227"][selected]')
        ->content_like(qr/Stazione precompilata/);
    $valid = 0;
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC&file=nested%2Fprimo.txt%3A' . ('b' x 64))
        ->status_is(200)->element_exists_not('select[name=station] option[value="1:225"][selected]')
        ->content_unlike(qr/Stazione precompilata/);
}

done_testing;
