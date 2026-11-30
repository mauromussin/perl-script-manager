use Mojo::Base -strict, -signatures;
use Test::More;
use DBI;
use File::Temp 'tempdir';
use FindBin;
use lib "$FindBin::Bin/../lib";
use Log::Any ();
use Mojo::File 'path';
use TestHelper;
use ScriptManager::Command::CaricaEventiCMP;
use ScriptManager::Exception;
use ScriptManager::Service::Context;

plan skip_all => 'Richiede un server MySQL isolato dedicato al test'
    unless ($ENV{TEST_EVENTI_ISOLATED_MYSQL} // '') eq '1';

{
    package EventiTestContext;
    use Mojo::Base -base, -signatures;
    has logs => sub { [] };
    sub log ($self, @args) { push @{$self->logs}, \@args }
    sub progress ($self, @args) { }
    sub check_cancel ($self) { }
}

my $dsn = 'DBI:MariaDB:host=' . ($ENV{MYSQL_HOST} // '') . ';port=' . ($ENV{MYSQL_PORT} // 3306);
my $db = DBI->connect($dsn, $ENV{MYSQL_USER}, $ENV{MYSQL_PASSWORD}, {RaiseError => 1, PrintError => 0});
my $schema = sprintf 'sm_eventi_test_%d_%d', $$, int rand 1_000_000;
my ($created_anagrafica, $created_schema) = (0, 0);
END {
    if ($db) {
        $db->do('DROP DATABASE ' . $db->quote_identifier($schema)) if $created_schema;
        $db->do('DROP DATABASE anagrafica') if $created_anagrafica;
        $db->disconnect;
    }
}
die "Il test richiede un server isolato senza database anagrafica\n"
    if $db->selectrow_array('SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = ?', undef, 'anagrafica');
$db->do('CREATE DATABASE anagrafica');
$created_anagrafica = 1;
$db->do('CREATE DATABASE ' . $db->quote_identifier($schema));
$created_schema = 1;
$db->do('CREATE TABLE anagrafica.aeroporti (row_id INT PRIMARY KEY, nome_aerop VARCHAR(4))');
$db->do('CREATE TABLE anagrafica.stazioni (row_id INT PRIMARY KEY, aeroporti_id INT, c_cab INT, name VARCHAR(25))');
$db->do("INSERT INTO anagrafica.aeroporti VALUES (1,'LIMC'),(2,'LIML')");
$db->do("INSERT INTO anagrafica.stazioni VALUES (1,1,227,'Stazione A'),(2,2,228,'Stazione B'),(3,NULL,229,'Non associata')");
$db->do('USE ' . $db->quote_identifier($schema));

my $dir = path(tempdir(CLEANUP => 1));
local $ENV{SCRIPT_MANAGER_TXT_ROOT} = "$dir";
my $header = 'Time (s);Duration (s);Durata (-10) (s);Contatore (n);Leq (dB);Leq (-10) (dB);SEL (dB);SEL (-10) (dB);LMax (dB);Simmetria (%)';
my $file = $dir->child('a.txt');
$file->spew("Titolo\n$header\n"
    . "2025-05-25 11:55:44;45;43;1;69.9;70.1;86.5;86.4;74.3;34\n"
    . "2025-05-25 11:55:44;45;43;2;69.9;71.1;87.5;87.4;75.3;34\n");
my $command = ScriptManager::Command::CaricaEventiCMP->new;
my $files = $command->eventi->files;
my $params = {database => $schema, airport => 'LIMC', file => "$files->[0]{name}:$files->[0]{sha256}",
    station => '1:227', date_from => '2025-05-25', date_to => '2025-05-25'};

my $stations = $command->eventi->stations($db, 'LIMC');
is_deeply [sort map { $_->{row_id} } @$stations], [1, 3], 'solo aeroporto scelto e stazioni senza aeroporto';

for my $unique (1, 0) {
    $db->do('DROP TABLE IF EXISTS st_eventi_cmp');
    $db->do('CREATE TABLE st_eventi_cmp (row_id INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY, '
        . 'id_centralina_cmp INT NOT NULL, Data_ora DATETIME NOT NULL, Durata INT NOT NULL, '
        . 'Leq DOUBLE NOT NULL, Leq_10 DOUBLE, Sel DOUBLE, Sel_10 DOUBLE, LMax DOUBLE, Correlato TINYINT'
        . ($unique ? ', UNIQUE KEY EVENTI (id_centralina_cmp, Data_ora, Durata, Leq)' : '')
        . ') ENGINE=MyISAM');
    my $ctx = EventiTestContext->new;
    my $result = $command->run($ctx, $params);
    like $result->{message}, qr/inseriti: 1; duplicati ignorati: 1/, "duplicati saltati (indice=$unique)";
    is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp'), 1, 'una sola riga inserita';
    my $row = $db->selectrow_arrayref('SELECT id_centralina_cmp, Data_ora, Durata, Leq, Leq_10 FROM st_eventi_cmp');
    is_deeply $row, [227, '2025-05-25 11:55:44', 45, 69.9, 70.1], 'salva c_cab, non row_id, e conserva la prima occorrenza';
    $result = $command->run($ctx, $params);
    like $result->{message}, qr/inseriti: 0; duplicati ignorati: 2/, 'riesecuzione idempotente';
    is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp'), 1, 'nessun duplicato dopo riesecuzione';

    eval { $command->run($ctx, {%$params, station => '2:228'}) };
    ok(ScriptManager::Exception->caught($@, 'invalid_associations'), 'altra localita rifiutata');
    $file->spew($file->slurp . "\n");
    eval { $command->run($ctx, $params) };
    ok(ScriptManager::Exception->caught($@, 'txt_changed'), 'cambio del file rifiutato prima delle scritture');
    is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp'), 1, 'nessuna scrittura dopo errore';
    $files = $command->eventi->files;
    $params->{file} = "$files->[0]{name}:$files->[0]{sha256}";
}

my $second = $dir->child('b.txt');
$second->spew("Titolo\n$header\n2025-02-30 11:55:44;45;43;1;69.9;70.1;86.5;86.4;74.3;34\n");
$files = $command->eventi->files;
my $other = {%$params, file => "$files->[1]{name}:$files->[1]{sha256}", station => '3:229'};
my $result = $command->run(EventiTestContext->new, $params);
like $result->{message}, qr/inseriti: 0; duplicati ignorati: 2/, 'file non selezionato invalido non viene importato';
eval { $command->run(EventiTestContext->new, $other) };
ok(ScriptManager::Exception->caught($@, 'txt_format'), 'file selezionato invalido blocca le scritture');
is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp'), 1, 'nessuna scrittura prima della verifica del file';
$second->spew("Titolo\n$header\n2025-05-25 11:55:44;45;43;1;69.9;70.1;86.5;86.4;74.3;34\n");
$files = $command->eventi->files;
$other->{file} = "$files->[1]{name}:$files->[1]{sha256}";
$result = $command->run(EventiTestContext->new, $other);
like $result->{message}, qr/inseriti: 1; duplicati ignorati: 0/, 'importa solo il file e la stazione selezionati';
is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp WHERE id_centralina_cmp = 229'), 1,
    'evento importato con c_cab della stazione senza aeroporto';
$db->do('UPDATE anagrafica.stazioni SET c_cab=225 WHERE row_id=1');
eval { $command->run(EventiTestContext->new, $params) };
ok(ScriptManager::Exception->caught($@, 'invalid_associations'), 'codice c_cab modificato dopo la scelta rifiutato');
$db->do('UPDATE anagrafica.stazioni SET c_cab=227 WHERE row_id=1');
$db->do("INSERT INTO anagrafica.stazioni VALUES (4,1,227,'Codice duplicato')");
eval { $command->run(EventiTestContext->new, $params) };
ok(ScriptManager::Exception->caught($@, 'invalid_associations'), 'codice c_cab ambiguo rifiutato');
is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp'), 2, 'nessuna scrittura con codice ambiguo';

$db->do('DELETE FROM anagrafica.stazioni WHERE row_id=4');
$second->spew("Titolo\n$header\n"
    . "2025-05-24 23:59:59;11;9;1;90;91;100;101;114;40\n"
    . "2025-05-25 00:00:00;11;9;2;90;91;100;101;112;40\n"
    . "2025-05-26 23:59:59;11;9;3;90;91;100;101;112;40\n"
    . "2025-05-27 00:00:00;11;9;4;90;91;100;101;114;40\n");
$files = $command->eventi->files;
$other->{file} = "$files->[1]{name}:$files->[1]{sha256}";
$other->{date_to} = '2025-05-26';
my $period_ctx = EventiTestContext->new;
$result = $command->run($period_ctx, $other);
like $result->{message}, qr/inseriti: 2; duplicati ignorati: 0; esclusi: 0/,
    'estremi inclusi, sospetti fuori periodo non richiedono revisione';
is $db->selectrow_array("SELECT COUNT(*) FROM st_eventi_cmp WHERE id_centralina_cmp=229 "
    . "AND Data_ora IN ('2025-05-25 00:00:00', '2025-05-26 23:59:59')"), 2, 'importa entrambi gli estremi';
is $db->selectrow_array("SELECT COUNT(*) FROM st_eventi_cmp WHERE id_centralina_cmp=229 "
    . "AND Data_ora IN ('2025-05-24 23:59:59', '2025-05-27 00:00:00')"), 0, 'eventi fuori periodo ignorati';
ok scalar(grep { $_->[1] =~ /4 eventi letti, 2 nel periodo .* 2 fuori periodo/ } @{$period_ctx->logs}),
    'conteggio eventi fuori periodo nel log';
my %all = %$other;
delete @all{qw(date_from date_to)};
my ($all_db, $all_input) = $command->eventi->prepare_import(\%all);
is scalar(@{$all_input->[0]{events}}), 4, 'senza date si considerano tutti gli eventi';
my $all_review = $command->eventi->calibration_review(\%all, $all_input);
$all_db->disconnect;
is_deeply [map { $_->{id} } @{$all_review->{candidates}}], ['0:3', '0:6'],
    'senza date anche i sospetti fuori dal precedente periodo richiedono revisione';
eval { $command->run(EventiTestContext->new, \%all) };
ok(ScriptManager::Exception->caught($@, 'calibration_review_required'), 'importazione completa non aggira la revisione');
eval { $command->run(EventiTestContext->new, {%all, date_from => '2025-05-25'}) };
ok(ScriptManager::Exception->caught($@, 'invalid_date_range'), 'una sola data rifiutata');
my $empty_ctx = EventiTestContext->new;
$result = $command->run($empty_ctx, {%$other, date_from => '2025-06-01', date_to => '2025-06-01'});
like $result->{message}, qr/inseriti: 0; duplicati ignorati: 0; esclusi: 0/, 'periodo senza eventi non scrive';
ok scalar(grep { $_->[0] eq 'warning' && $_->[1] =~ /Nessun evento nel periodo/ } @{$empty_ctx->logs}),
    'periodo vuoto segnalato';
eval { $command->run(EventiTestContext->new, {%$other, date_from => '2025-05-27', date_to => '2025-05-25'}) };
ok(ScriptManager::Exception->caught($@, 'invalid_date_range'), 'periodo invertito rifiutato');
eval { $command->run(EventiTestContext->new, {%$other, date_from => '2025-02-30'}) };
ok(ScriptManager::Exception->caught($@, 'invalid_date_range'), 'data inesistente rifiutata');
$second->spew("Titolo\n$header\n"
    . "2025-05-24 23:59:59;11;9;1;*;91;100;101;114;40\n"
    . "2025-05-25 00:00:00;11;9;2;90;91;100;101;112;40\n");
$files = $command->eventi->files;
$other->{file} = "$files->[1]{name}:$files->[1]{sha256}";
eval { $command->run(EventiTestContext->new, $other) };
ok(ScriptManager::Exception->caught($@, 'txt_format'), 'riga invalida fuori periodo blocca la verifica del file');
is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp'), 4, 'nessuna scrittura dopo errore fuori periodo';
$second->remove;
$file->spew("Titolo\n$header\n"
    . "2025-05-25 11:55:01;10.5;9;1;90;91;100;101;113;40\n"
    . "2025-05-25 11:55:02;11;9;2;90;91;100;101;115;41\n"
    . "2025-05-25 11:55:03;11;9;3;90;91;100;101;112;42\n");
$files = $command->eventi->files;
$params->{file} = "$files->[0]{name}:$files->[0]{sha256}";
for my $unique (1, 0) {
    $db->do('DROP TABLE IF EXISTS st_eventi_cmp');
    $db->do('CREATE TABLE st_eventi_cmp (row_id INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY, '
        . 'id_centralina_cmp INT NOT NULL, Data_ora DATETIME NOT NULL, Durata INT NOT NULL, '
        . 'Leq DOUBLE NOT NULL, Leq_10 DOUBLE, Sel DOUBLE, Sel_10 DOUBLE, LMax DOUBLE, Correlato TINYINT'
        . ($unique ? ', UNIQUE KEY EVENTI (id_centralina_cmp, Data_ora, Durata, Leq)' : '')
        . ') ENGINE=MyISAM');
    $db->do("INSERT INTO st_eventi_cmp (id_centralina_cmp, Data_ora, Durata, Leq, LMax) "
        . "VALUES (227, '2025-05-25 11:55:01', 11, 90, 113)");
    my $ctx = EventiTestContext->new;
    eval { $command->run($ctx, $params) };
    ok(ScriptManager::Exception->caught($@, 'calibration_review_required'), 'sospetti richiedono revisione prima di scrivere');
    is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp'), 1, 'nessuna scrittura senza revisione';
    my ($review_db, $input) = $command->eventi->prepare_import($params);
    my $review = $command->eventi->calibration_review($params, $input);
    $review_db->disconnect;
    my $approved = {%$params, review_hash => $review->{fingerprint}, exclusions => ['0:3']};
    eval { $command->run($ctx, {%$approved, review_hash => 'a' x 64}) };
    ok(ScriptManager::Exception->caught($@, 'calibration_review_required'), 'revisione non corrispondente rifiutata');
    eval { $command->run($ctx, {%$approved, date_to => '2025-05-26'}) };
    ok(ScriptManager::Exception->caught($@, 'calibration_review_required'), 'cambio periodo richiede nuova revisione');
    eval { $command->run($ctx, {%$approved, exclusions => ['0:5']}) };
    ok(ScriptManager::Exception->caught($@, 'invalid_calibration_review'), 'evento ordinario non escludibile');
    my $result = $command->run($ctx, $approved);
    like $result->{message}, qr/inseriti: 2; duplicati ignorati: 0; esclusi: 1/, "esclusione individuale e importazione (indice=$unique)";
    is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp'), 3, 'evento preesistente non rimosso; altri importati';
    my ($log) = grep { $_->[0] eq 'error' && $_->[2] eq 'operation' && $_->[3] eq 'calibration_excluded' } @{$ctx->logs};
    ok $log, 'esclusione registrata come ERROR non bloccante';
    my %metadata = @$log[2 .. $#$log];
    is $metadata{event}{original}{duration}, '10.5', 'log contiene dati originali';
    is $metadata{event}{interpreted}{lmax}, 113, 'log contiene dati interpretati';
    $db->do("DELETE FROM st_eventi_cmp WHERE Data_ora <> '2025-05-25 11:55:01'");
    my $keep_ctx = EventiTestContext->new;
    $result = $command->run($keep_ctx, {%$params, review_hash => $review->{fingerprint}});
    like $result->{message}, qr/inseriti: 2; duplicati ignorati: 1; esclusi: 0/,
        'senza selezioni anche i sospetti sono importati normalmente';
    ok !grep($_->[0] eq 'error', @{$keep_ctx->logs}), 'nessuna esclusione registrata';
}

SKIP: {
    skip 'TEST_ONLINE non impostata', 9 unless TestHelper::online();
    $db->do('DELETE FROM st_eventi_cmp');
    my $t = TestHelper::mojo();
    my $repo = $t->app->repo;
    my $id = $repo->create_execution(procedure_code => 'carica_eventi_cmp',
        requested_by => 'test', parameters => $params);
    my $ctx = ScriptManager::Service::Context->new(execution_id => $id,
        repo => $repo, logger => Log::Any->get_logger(category => 'EventiTest'));
    my ($review_db, $input) = $command->eventi->prepare_import($params);
    my $review = $command->eventi->calibration_review($params, $input);
    $review_db->disconnect;
    my $result = $command->run($ctx, {%$params, review_hash => $review->{fingerprint}, exclusions => ['0:3']});
    ok $result->{success}, 'ERROR non blocca un contesto reale';
    my ($event) = grep { ($_->{metadata}{operation} // '') eq 'calibration_excluded' } @{$repo->list_events($id)};
    is $event->{level}, 'error', 'livello ERROR persistito in PostgreSQL';
    is $event->{metadata}{event}{original}{lmax}, '113', 'dati originali nei metadati JSONB';
    $t->get_ok("/api/executions/$id")->status_is(200);
    my ($api_event) = grep { ($_->{metadata}{operation} // '') eq 'calibration_excluded' }
        @{$t->tx->res->json->{events}};
    is $api_event->{metadata}{event}{interpreted}{duration}, 11, 'metadati consultabili via API';
    $t->get_ok("/executions/$id")->status_is(200)->content_like(qr/Dati evento escluso \(JSON\)/);
}

SKIP: {
    skip 'TEST_ONLINE non impostata', 1 unless TestHelper::online();
    subtest 'revisione web e worker sullo stesso input' => sub {
        $db->do('DELETE FROM st_eventi_cmp');
        $second->spew("Titolo\n$header\n"
            . "2025-05-25 12:00:00;11;9;1;90;91;100;101;114;40\n"
            . "2025-05-26 12:00:00;11;9;2;90;91;100;101;114;40\n"
            . "2025-05-26 13:00:00;11;9;3;90;91;100;101;112;40\n"
            . "2025-05-27 12:00:00;11;9;3;90;91;100;101;112;40\n");
        $files = $command->eventi->files;
        my $batch = {database => $schema, airport => 'LIMC', imports => [
            {file => "$files->[0]{name}:$files->[0]{sha256}", station => '1:227'},
            {file => "$files->[1]{name}:$files->[1]{sha256}", station => '1:227',
                date_from => '2025-05-26', date_to => '2025-05-26'},
        ]};
        my ($batch_db, $batch_input) = $command->eventi->prepare_import($batch);
        is_deeply [map { scalar @{$_->{events}} } @$batch_input], [3, 2],
            'periodi indipendenti per file della stessa stazione';
        my $batch_review = $command->eventi->calibration_review($batch, $batch_input);
        $batch_db->disconnect;
        is_deeply [map { $_->{id} } @{$batch_review->{candidates}}], ['0:3', '0:4', '1:4'],
            'candidati identificati in entrambi i file e solo nel periodo';
        my $ranged = {%$batch, imports => [
            {%{$batch->{imports}[0]}, date_from => '2025-05-25', date_to => '2025-05-25'},
            {%{$batch->{imports}[1]}, date_from => '2025-05-25', date_to => '2025-05-26'}]};
        my ($ranged_db, $ranged_input) = $command->eventi->prepare_import($ranged);
        is_deeply [map { scalar @{$_->{events}} } @$ranged_input], [3, 3],
            'periodi diversi per la stessa stazione includono entrambi gli estremi';
        $ranged_db->disconnect;
        my $changed = {%$batch, imports => [$batch->{imports}[0], {
            %{$batch->{imports}[1]}, date_from => '2025-05-27', date_to => '2025-05-27'}]};
        my ($changed_db, $changed_input) = $command->eventi->prepare_import($changed);
        isnt $command->eventi->calibration_review($changed, $changed_input)->{fingerprint},
            $batch_review->{fingerprint}, 'impronta include anche periodo del file senza candidati';
        $changed_db->disconnect;
        eval { $command->run(EventiTestContext->new, {%$changed, review_hash => $batch_review->{fingerprint}}) };
        ok(ScriptManager::Exception->caught($@, 'calibration_review_required'),
            'modifica di un periodo invalida la revisione prima di scrivere');
        my $no_suspects = {%$changed, imports => [
            {%{$changed->{imports}[0]}, date_from => '2025-05-26', date_to => '2025-05-26'},
            $changed->{imports}[1]]};
        eval { $command->run(EventiTestContext->new, {%$no_suspects, review_hash => $batch_review->{fingerprint}}) };
        ok(ScriptManager::Exception->caught($@, 'calibration_review_required'),
            'revisione non piu valida anche se nessun sospetto rimane');
        eval { $command->run(EventiTestContext->new, {%$batch, imports => [
            $batch->{imports}[0], $batch->{imports}[0]]}) };
        ok(ScriptManager::Exception->caught($@, 'invalid_associations'), 'file ripetuto rifiutato');
        eval { $command->run(EventiTestContext->new, {%$batch, imports => [
            $batch->{imports}[0], {%{$batch->{imports}[1]}, station => '2:228'}]}) };
        ok(ScriptManager::Exception->caught($@, 'invalid_associations'), 'stazione non valida nel secondo file blocca il lotto');
        $second->spew("Titolo\n$header\n2025-02-30 12:00:00;11;9;1;90;91;100;101;112;40\n");
        my $bad_files = $command->eventi->files;
        eval { $command->run(EventiTestContext->new, $batch) };
        ok(ScriptManager::Exception->caught($@, 'txt_changed'), 'cambio del secondo file blocca tutte le scritture');
        my $bad = {%$batch, imports => [$batch->{imports}[0], {
            %{$batch->{imports}[1]}, file => "$bad_files->[1]{name}:$bad_files->[1]{sha256}"}]};
        eval { $command->run(EventiTestContext->new, $bad) };
        ok(ScriptManager::Exception->caught($@, 'txt_format'), 'ultimo file invalido blocca l intero precontrollo');
        is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp'), 0, 'nessuna scrittura prima del precontrollo completo';
        $second->spew("Titolo\n$header\n"
            . "2025-05-25 12:00:00;11;9;1;90;91;100;101;114;40\n"
            . "2025-05-26 12:00:00;11;9;2;90;91;100;101;114;40\n"
            . "2025-05-26 13:00:00;11;9;3;90;91;100;101;112;40\n"
            . "2025-05-27 12:00:00;11;9;3;90;91;100;101;112;40\n");
        my $t = TestHelper::mojo();
        $t->get_ok("/procedures/carica_eventi_cmp?database=$schema&airport=LIMC")->status_is(200);
        my $token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
        my %form = (csrf_token => $token, database => $schema, airport => 'LIMC',
            selected_file => ['0', '1'], file_0 => $batch->{imports}[0]{file}, station_0 => '1:227',
            file_1 => $batch->{imports}[1]{file}, station_1 => '3:229', filter_1 => 1,
            date_from_1 => '2025-05-26', date_to_1 => '2025-05-26');
        $t->post_ok('/procedures/carica_eventi_cmp/run' => form => \%form)->status_is(200)
            ->element_exists('input[name=exclusions][value="0:3"]')
            ->element_exists('input[name=exclusions][value="0:4"]')
            ->element_exists('input[name=exclusions][value="1:4"]')
            ->element_exists_not('input[name=exclusions][value="1:3"]');
        $form{review_hash} = $t->tx->res->dom->at('input[name=review_hash]')->attr('value');
        $form{csrf_token} = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
        $form{exclusions} = ['0:3', '1:4'];
        $form{confirm_calibration_review} = 1;
        $t->post_ok('/procedures/carica_eventi_cmp/run' => form => \%form)->status_is(302);
        my ($id) = $t->tx->res->headers->location =~ m{/executions/([^/]+)};
        $t->app->execution_service->execute($id);
        my $execution = $t->app->repo->get_execution($id);
        is $execution->{status}, 'completed', 'worker completa la richiesta approvata';
        ok !exists $execution->{parameters}{imports}[0]{date_from}, 'date assenti: importazione completa predefinita';
        is $db->selectrow_array('SELECT COUNT(*) FROM st_eventi_cmp'), 3,
            'worker esclude i sospetti selezionati nei due file';
        is $db->selectrow_array("SELECT COUNT(*) FROM st_eventi_cmp WHERE id_centralina_cmp=229 "
            . "AND Data_ora='2025-05-26 13:00:00'"), 1, 'secondo file importato nella propria stazione';
        my @events = grep { ($_->{metadata}{operation} // '') eq 'calibration_excluded' }
            @{$t->app->repo->list_events($id)};
        is scalar @events, 2, 'worker registra entrambe le esclusioni';
        is $events[0]{metadata}{event}{original}{lmax}, '113', 'worker registra il sospetto escluso';
    };
}

done_testing;
