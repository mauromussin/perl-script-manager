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
        return (bless({}, 'EventiWebDB'), [{name => 'nested/primo.txt', sha256 => $sha,
            station => 227, station_id => 1, station_name => 'Prima', events => $events}]);
    };
    $t->get_ok('/procedures/carica_eventi_cmp')->status_is(200)
        ->element_exists('input[name=database]')->element_exists_not('select[name=stations]');
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC')->status_is(200)
        ->element_exists('input[name=files][value="nested/primo.txt"]')
        ->element_exists('input[name=hashes][value="' . $sha . '"]')
        ->element_exists('select[name=stations] option[value="3:229"]')
        ->content_like(qr/Prima \(codice 227\)/)
        ->content_like(qr/aeroporto non associato/);
    my $token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => {
        csrf_token => $token, database => 'radar_test', airport => 'LIMC',
        files => ['nested/primo.txt', 'secondo.txt'], hashes => [$sha, $sha], stations => ['1:227', '3:229'],
    })->status_is(302);
    my ($id) = $t->tx->res->headers->location =~ m{/executions/([^/]+)};
    my $execution = $t->app->repo->get_execution($id);
    is_deeply $execution->{parameters}{files}, ['nested/primo.txt', 'secondo.txt'], 'file conservati in ordine';
    is_deeply $execution->{parameters}{stations}, ['1:227', '3:229'], 'associazioni e codici conservati in ordine';

    $with_suspect = 1;
    $t->get_ok('/procedures/carica_eventi_cmp?database=radar_test&airport=LIMC')->status_is(200);
    $token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
    my %form = (csrf_token => $token, database => 'radar_test', airport => 'LIMC',
        files => ['nested/primo.txt', 'secondo.txt'], hashes => [$sha, $sha], stations => ['1:227', '3:229']);
    $t->post_ok('/procedures/carica_eventi_cmp/run' => form => {
        %form, review_hash => 'b' x 64, confirm_calibration_review => 1, exclusions => ['0:3'],
    })->status_is(409);
    $t->post_ok('/api/procedures/carica_eventi_cmp/executions' => json => {
        database => 'radar_test', airport => 'LIMC', files => $form{files},
        hashes => $form{hashes}, stations => $form{stations}, review_hash => 'b' x 64,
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

done_testing;
