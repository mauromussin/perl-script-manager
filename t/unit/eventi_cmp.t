use Mojo::Base -strict, -signatures;
use Test::More;
use File::Temp 'tempdir';
use Mojo::File 'path';
use Mojo::Parameters;
use ScriptManager::Exception;
use ScriptManager::Service::EventiCMP;

my $root = path(tempdir(CLEANUP => 1));
local $ENV{SCRIPT_MANAGER_TXT_ROOT} = "$root";
my $service = ScriptManager::Service::EventiCMP->new;
my $form = Mojo::Parameters->new;
$form->append(selected_file => 1, file_0 => 'ignored.txt', station_0 => '',
    file_1 => 'chosen.txt', station_1 => '1:227', date_from_1 => '2025-01-01',
    date_to_1 => '2025-01-31');
is_deeply $service->form_input($form, {})->{imports},
    [{file => 'chosen.txt', station => '1:227'}],
    'file non selezionato e date senza flag non sono utilizzati';
$form->append(filter_1 => 1);
is_deeply $service->form_input($form, {})->{imports},
    [{file => 'chosen.txt', station => '1:227', date_from => '2025-01-01', date_to => '2025-01-31'}],
    'flag attivo conserva il periodo della riga';
my $header = 'Time (s);Duration (s);Durata (-10) (s);Contatore (n);Leq (dB);Leq (-10) (dB);SEL (dB);SEL (-10) (dB);LMax (dB);Simmetria (%)';
my $dir = $root->child('nested')->make_path;
my $file = $dir->child('eventi.txt');
$file->spew("Titolo\n$header\n2025-05-25 11:55:44;45.2;43;1;69.9;70.1;86.5;86.4;74.3;34\n");
my $files = $service->files;
is scalar(@$files), 1, 'scansione ricorsiva';
is $files->[0]{name}, 'nested/eventi.txt', 'percorso relativo';
is_deeply $service->read_events($files->[0]{name}, $files->[0]{sha256}),
    [['2025-05-25 11:55:44', 45, 69.9, 70.1, 86.5, 86.4, 74.3]], 'ora locale e colonne correttamente mappate';

my $old_hash = $files->[0]{sha256};
$file->spew("Titolo\n01/01/2025\n00:00:00\n$header\n10;45;43;1;69.9;70.1;86.5;86.4;74.3;34\n");
eval { $service->read_events('nested/eventi.txt', $old_hash) };
ok(ScriptManager::Exception->caught($@, 'txt_changed'), 'file modificato rifiutato');
$files = $service->files;
is_deeply $service->read_events($files->[0]{name}, $files->[0]{sha256}),
    [['2025-01-01 00:00:10', 45, 69.9, 70.1, 86.5, 86.4, 74.3]], 'formato legacy accettato';

$file->spew("Titolo\n30/03/2025\n03:00:00\n$header\n0;45;43;1;69.9;70.1;86.5;86.4;74.3;34\n");
$files = $service->files;
is $service->read_events($files->[0]{name}, $files->[0]{sha256})->[0][0],
    '2025-03-30 04:00:00', 'formato a secondi preserva il calcolo legacy nel cambio ora';

for my $case (
    ["Titolo\n$header\n2025-02-30 11:55:44;45;43;1;69.9;70.1;86.5;86.4;74.3;34\n", 'data inesistente'],
    ["Titolo\n$header\n2025-05-25 11:55:44;-0.1;43;1;69.9;70.1;86.5;86.4;74.3;34\n", 'durata negativa'],
    ["Titolo\n" . ($header =~ s/Leq \(dB\)/Wrong (dB)/r) . "\n2025-05-25 11:55:44;45;43;1;69.9;70.1;86.5;86.4;74.3;34\n", 'intestazione errata'],
    ["Titolo\n$header\n2025-05-25 11:55:44;45;43;1;*;70.1;86.5;86.4;74.3;34\n", 'valore non numerico'],
) {
    $file->spew($case->[0]);
    $files = $service->files;
    eval { $service->read_events($files->[0]{name}, $files->[0]{sha256}) };
    ok(ScriptManager::Exception->caught($@, 'txt_format'), $case->[1] . ' bloccata');
}
eval { $service->read_events('../eventi.txt', 'x') };
ok(ScriptManager::Exception->caught($@, 'invalid_txt_file'), 'path traversal rifiutato');

$file->spew("Titolo\n$header\n"
    . "2025-05-25 11:55:01;10.49;9;1;90;91;100;101;113;40\n"
    . "2025-05-25 11:55:02;10.50;9;2;90;91;100;101;113;40\n"
    . "2025-05-25 11:55:03;11;9;3;90;91;100;101;115;40\n"
    . "2025-05-25 11:55:04;11;9;4;90;91;100;101;112.999;40\n"
    . "2025-05-25 11:55:05;11;9;5;90;91;100;101;115.001;40\n");
$files = $service->files;
my $events = $service->read_events($files->[0]{name}, $files->[0]{sha256}, 1);
my $input = [{name => $files->[0]{name}, sha256 => $files->[0]{sha256},
    station => 227, station_id => 1, station_name => 'Prima', events => $events}];
my $params = {database => 'radar', airport => 'LIMC', file => "$files->[0]{name}:$files->[0]{sha256}",
    station => '1:227', date_from => '2025-05-25', date_to => '2025-05-25'};
my $review = $service->calibration_review($params, $input);
is_deeply [map { $_->{id} } @{$review->{candidates}}], ['0:4', '0:5'],
    'estremi LMax inclusi e durata arrotondata strettamente superiore a 10';
is $review->{candidates}[0]{original}{duration}, '10.50', 'durata originale conservata';
is $review->{candidates}[0]{interpreted}{duration}, 11, 'durata arrotondata conservata';
is $review->{fingerprint}, $service->calibration_review($params, $input)->{fingerprint}, 'revisione riproducibile';
isnt $review->{fingerprint}, $service->calibration_review(
    {%$params, date_to => '2025-05-26'}, $input)->{fingerprint}, 'revisione vincolata al periodo';
$input->[0]{station_name} = 'Altra';
isnt $review->{fingerprint}, $service->calibration_review($params, $input)->{fingerprint}, 'revisione vincolata alla stazione';

done_testing;
