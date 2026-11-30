package ScriptManager::Service::EventiCMP;
use Mojo::Base -base, -signatures;

use DBI;
use Digest::SHA 'sha256_hex';
use Encode qw(decode FB_CROAK);
use File::Find;
use File::Spec;
use Mojo::File 'path';
use Mojo::JSON 'encode_json';
use ScriptManager::Exception;
use ScriptManager::Service::ValidationWindow;
use Time::Local qw(timegm timelocal);
use POSIX qw(strftime tzset);

has connect_db => sub { sub (@args) { DBI->connect(@args) } };
has 'repo';

sub connect ($self, $database) {
    ScriptManager::Exception->throw('invalid_database', 'Nome database MySQL non valido')
        unless ($database // '') =~ /\A[A-Za-z0-9_]{1,64}\z/;
    for my $key (qw(MYSQL_HOST MYSQL_USER MYSQL_PASSWORD)) {
        ScriptManager::Exception->throw('mysql_config', "Configurazione $key mancante")
            unless defined $ENV{$key} && length $ENV{$key};
    }
    my $port = $ENV{MYSQL_PORT} // 3306;
    ScriptManager::Exception->throw('mysql_config', 'Host o porta MySQL non validi')
        unless $ENV{MYSQL_HOST} =~ /\A[A-Za-z0-9.:-]+\z/ && $port =~ /\A\d+\z/ && $port > 0 && $port <= 65535;
    my $db = eval {
        $self->connect_db->(
            "DBI:MariaDB:database=$database;host=$ENV{MYSQL_HOST};port=$port",
            $ENV{MYSQL_USER}, $ENV{MYSQL_PASSWORD},
            {RaiseError => 1, PrintError => 0, AutoCommit => 1, mariadb_auto_reconnect => 0});
    };
    my $error = $@;
    die $error if ScriptManager::Exception->caught($error);
    ScriptManager::Exception->throw('mysql_connect',
        'Connessione MySQL fallita: verificare host, porta, credenziali e database')
        unless $db;
    return $db;
}

sub stations ($self, $db, $airport) {
    ScriptManager::Exception->throw('invalid_airport', 'Aeroporto non valido')
        unless ($airport // '') =~ /\A(?:LIMC|LIML|LIME|LIPO)\z/;
    return $db->selectall_arrayref(
        'SELECT s.row_id, s.c_cab, s.name AS nome, a.nome_aerop AS aeroporto '
        . 'FROM anagrafica.stazioni s '
        . 'LEFT JOIN anagrafica.aeroporti a ON a.row_id = s.aeroporti_id '
        . 'WHERE a.nome_aerop = ? OR a.row_id IS NULL ORDER BY a.nome_aerop IS NULL, s.name, s.row_id',
        {Slice => {}}, $airport);
}

sub files ($self) {
    my $root = path($ENV{SCRIPT_MANAGER_TXT_ROOT} // '/app/var/input-txt')->realpath;
    ScriptManager::Exception->throw('txt_root_unavailable',
        'Cartella TXT non disponibile: verificare il mount FILE_TXT_ROOT e i permessi')
        unless defined $root && -d $root && -r $root;
    my @files;
    find({no_chdir => 1, wanted => sub {
        my $file = $File::Find::name;
        if (-d $file) {
            ScriptManager::Exception->throw('invalid_txt_file', "Cartella simbolica non ammessa: $file") if -l $file;
            ScriptManager::Exception->throw('txt_read', "Cartella TXT non accessibile: $file")
                unless -r $file && -x $file;
            return;
        }
        return unless /\.txt\z/i;
        ScriptManager::Exception->throw('invalid_txt_file', "Collegamento simbolico non ammesso: $file") if -l $file;
        return unless -f $file;
        my $real = path($file)->realpath;
        my $relative = defined $real ? File::Spec->abs2rel("$real", "$root") : '..';
        ScriptManager::Exception->throw('invalid_txt_file', 'File TXT fuori dalla cartella consentita')
            if $relative =~ m{\A\.\.(?:/|\z)} || File::Spec->file_name_is_absolute($relative);
        open my $fh, '<:raw', $real or ScriptManager::Exception->throw('txt_read', "Impossibile leggere $relative: $!");
        my $sha = Digest::SHA->new(256)->addfile($fh)->hexdigest;
        close $fh or ScriptManager::Exception->throw('txt_read', "Impossibile chiudere $relative: $!");
        push @files, {name => $relative, sha256 => $sha};
    }}, "$root");
    ScriptManager::Exception->throw('txt_files_missing', 'Nessun file TXT nella cartella configurata')
        unless @files;
    return [sort { $a->{name} cmp $b->{name} } @files];
}

sub preview ($self, $database, $airport) {
    my $files = $self->files;
    my $db = $self->connect($database);
    my $stations = $self->stations($db, $airport);
    $db->disconnect;
    ScriptManager::Exception->throw('stations_missing', 'Nessuna stazione disponibile per questo aeroporto')
        unless @$stations;
    my $target = join ':', lc($ENV{MYSQL_HOST}), 0 + ($ENV{MYSQL_PORT} // 3306), $database;
    my $defaults = $self->repo->eventi_station_defaults($airport, $target);
    for my $file (@$files) {
        my $remembered = $defaults->{$file->{name}};
        next unless defined $remembered;
        my ($id, $code) = $remembered =~ /\A([1-9]\d*):(\d+)\z/;
        my @matching = grep { defined $_->{c_cab} && $_->{c_cab} eq ($code // '') } @$stations;
        $file->{remembered_station} = $remembered
            if defined $id && @matching == 1 && $matching[0]{row_id} == $id;
    }
    return {files => $files, stations => $stations};
}

sub form_input ($self, $form, $input) {
    my @imports;
    for my $index (@{$form->every_param('selected_file')}) {
        unless ($index =~ /\A(?:0|[1-9]\d{0,5})\z/) {
            push @imports, {};
            next;
        }
        my $entry = {file => $form->param("file_$index") // '',
            station => $form->param("station_$index") // ''};
        if (defined $form->param("filter_$index")) {
            $entry->{date_from} = $form->param("date_from_$index") // '';
            $entry->{date_to} = $form->param("date_to_$index") // '';
        }
        push @imports, $entry;
    }
    $input->{imports} = \@imports;
    delete @{$input}{qw(file station date_from date_to)};
    return $input;
}

sub imports ($self, $params) {
    if (exists $params->{imports}) {
        ScriptManager::Exception->throw('invalid_associations', 'Parametri di importazione incompatibili')
            if grep { exists $params->{$_} } qw(file station date_from date_to);
        ScriptManager::Exception->throw('invalid_associations', 'Selezionare almeno un file TXT')
            unless ref $params->{imports} eq 'ARRAY' && @{$params->{imports}};
        return $params->{imports};
    }
    return [{map { exists $params->{$_} ? ($_ => $params->{$_}) : () }
        qw(file station date_from date_to)}];
}

sub read_events ($self, $name, $expected_sha, $detailed = 0) {
    my $root = path($ENV{SCRIPT_MANAGER_TXT_ROOT} // '/app/var/input-txt')->realpath;
    ScriptManager::Exception->throw('invalid_txt_file', 'Percorso TXT non valido')
        unless defined $root && defined $name && $name =~ /\.txt\z/i
        && !File::Spec->file_name_is_absolute($name) && $name !~ /\\/
        && $name !~ m{(?:\A|/)\.{1,2}(?:/|\z)};
    my $file = $root->child(split m{/}, $name);
    my $real = $file->realpath;
    my $rel = defined $real ? File::Spec->abs2rel("$real", "$root") : '..';
    ScriptManager::Exception->throw('invalid_txt_file', "File TXT non disponibile o fuori dalla cartella: $name")
        if !defined $real || !-f $real || !-r $real || -l $file || $rel =~ m{\A\.\.(?:/|\z)};
    open my $fh, '<:raw', $real or ScriptManager::Exception->throw('txt_read', "Impossibile leggere $name: $!");
    local $/;
    my $bytes = <$fh>;
    close $fh or ScriptManager::Exception->throw('txt_read', "Impossibile chiudere $name: $!");
    $bytes //= '';
    ScriptManager::Exception->throw('txt_changed', "Il file $name e cambiato: ripetere l'associazione")
        unless defined $expected_sha && sha256_hex($bytes) eq $expected_sha;
    my $text = eval { decode('UTF-8', $bytes, FB_CROAK) };
    ScriptManager::Exception->throw('txt_format', "Codifica UTF-8 non valida in $name") if $@;
    my @lines = split /\n/, $text, -1;
    s/\r\z// for @lines;
    s/^\x{FEFF}// for @lines;
    my $header = $lines[1] // '';
    my $offset;
    if ($header =~ m{\A(\d{2})/(\d{2})/(\d{4})\z}) {
        my ($day, $month, $year) = ($1, $2, $3);
        my $time = $lines[2] // '';
        ScriptManager::Exception->throw('txt_format', "Ora iniziale non valida in $name")
            unless $time =~ /\A(\d{2}):(\d{2}):(\d{2})\z/ && $1 < 24 && $2 < 60 && $3 < 60;
        my ($h, $m, $s) = ($1, $2, $3);
        $self->_datetime(sprintf('%04d-%02d-%02d %02d:%02d:%02d', $year, $month, $day, $h, $m, $s), $name, 2);
        local $ENV{TZ} = 'Europe/Rome';
        tzset();
        $offset = timelocal(0, 0, 0, $day, $month - 1, $year) + $h * 3600 + $m * 60 + $s;
        $header = $lines[3] // '';
        splice @lines, 0, 4;
    } else {
        splice @lines, 0, 2;
    }
    tzset() if defined $offset;
    my @header = map { my $v = lc $_; $v =~ s/\s+//g; $v } split /;/, $header, -1;
    my @expected = ('time(s)', 'duration(s)', 'durata(-10)(s)', 'contatore(n)', 'leq(db)',
        'leq(-10)(db)', 'sel(db)', 'sel(-10)(db)', 'lmax(db)', 'simmetria(%)');
    ScriptManager::Exception->throw('txt_format', "Intestazione non riconosciuta in $name")
        unless @header == @expected && !grep { $header[$_] ne $expected[$_] } 0 .. $#expected;
    my @events;
    my $line_number = defined $offset ? 4 : 2;
    for my $line (@lines) {
        $line_number++;
        next if $line =~ /^\s*$/;
        my @v = split /;/, $line, -1;
        ScriptManager::Exception->throw('txt_format', "$name riga $line_number: attese 10 colonne")
            unless @v == 10;
        s/^\s+|\s+$//g for @v;
        my @source = @v;
        my $date;
        if (defined $offset) {
            ScriptManager::Exception->throw('txt_format', "$name riga $line_number: tempo non valido")
                unless $v[0] =~ /\A\d+(?:[.,]\d+)?\z/;
            $v[0] =~ tr/,/./;
            local $ENV{TZ} = 'Europe/Rome';
            tzset();
            $date = strftime('%Y-%m-%d %H:%M:%S', localtime($offset + int($v[0] + 0.5)));
        } else {
            $date = $self->_datetime($v[0], $name, $line_number);
        }
        tzset() if defined $offset;
        for my $i (1, 4, 5, 6, 7, 8) {
            $v[$i] =~ tr/,/./;
            ScriptManager::Exception->throw('txt_format', "$name riga $line_number: valore non valido nella colonna " . ($i + 1))
                unless $v[$i] =~ /\A-?(?:\d+(?:\.\d*)?|\.\d+)\z/;
        }
        ScriptManager::Exception->throw('txt_format', "$name riga $line_number: durata fuori intervallo")
            if $v[1] < 0 || $v[1] > 2147483647;
        my $values = [$date, int($v[1] + 0.5), map { 0 + $v[$_] } (4, 5, 6, 7, 8)];
        push @events, $detailed ? {
            values => $values, line => $line_number,
            $self->calibration_candidate($values) ? (source => \@source) : (),
        } : $values;
    }
    ScriptManager::Exception->throw('txt_format', "Nessun evento valido in $name") unless @events;
    return \@events;
}

sub prepare_import ($self, $params, $ctx = undef) {
    my $imports = $self->imports($params);
    my $files = $self->files;
    my %available = map { $_->{name} => $_->{sha256} } @$files;
    my (@selected, %seen);
    for my $entry (@$imports) {
        ScriptManager::Exception->throw('invalid_associations', 'Associazione file non valida')
            unless ref $entry eq 'HASH';
        ScriptManager::Service::ValidationWindow->validate_params($entry);
        my ($name, $hash) = ($entry->{file} // '') =~ /\A(.+):([a-f0-9]{64})\z/s;
        ScriptManager::Exception->throw('invalid_txt_file', 'Selezionare un file TXT valido')
            unless defined $name;
        ScriptManager::Exception->throw('invalid_associations', "File selezionato piu volte: $name")
            if $seen{$name}++;
        ScriptManager::Exception->throw('txt_changed', "Il file TXT $name e cambiato o non e piu disponibile: ripetere la ricerca")
            unless exists $available{$name} && $available{$name} eq $hash;
        push @selected, {entry => $entry, name => $name, sha256 => $hash};
    }

    $ctx->progress(0, 'Verifica file e stazioni') if $ctx;
    my $db = $self->connect($params->{database});
    my @input;
    my $ok = eval {
        my $allowed = $self->stations($db, $params->{airport});
        my %allowed = map { $_->{row_id} => $_ } @$allowed;
        my %codes;
        $codes{$_->{c_cab}}++ for grep { defined $_->{c_cab} } @$allowed;
        for my $i (0 .. $#selected) {
            $ctx->check_cancel if $ctx;
            my ($entry, $name, $hash) = @{$selected[$i]}{qw(entry name sha256)};
            my ($id, $expected_code) = ($entry->{station} // '') =~ /\A([1-9]\d*):(\d+)\z/;
            ScriptManager::Exception->throw('invalid_associations', "Stazione non valida per $name")
                unless defined $id && $allowed{$id};
            my $code = $allowed{$id}{c_cab};
            ScriptManager::Exception->throw('invalid_associations',
                "Codice c_cab cambiato, mancante, non valido o ambiguo per la stazione $allowed{$id}{nome}")
                unless defined $code && $code =~ /\A\d+\z/ && $code <= 2147483647
                && $code eq $expected_code && $codes{$code} == 1;
            my $events = $self->read_events($name, $hash, 1);
            my $read = @$events;
            my @within = grep {
                my $date = substr($_->{values}[0], 0, 10);
                !defined $entry->{date_from} || ($date ge $entry->{date_from} && $date le $entry->{date_to});
            } @$events;
            push @input, {name => $name, sha256 => $hash, station => $code,
                station_id => $id, station_name => $allowed{$id}{nome}, events => \@within};
            if ($ctx) {
                my $period = defined $entry->{date_from}
                    ? "$entry->{date_from} - $entry->{date_to}" : 'tutte le date';
                $ctx->log(info => "$name: $read eventi letti, " . scalar(@within)
                    . " nel periodo $period, "
                    . ($read - @within) . " fuori periodo; stazione $allowed{$id}{nome} (c_cab $code)");
                $ctx->log(warning => "$name: Nessun evento nel periodo selezionato") unless @within;
                $ctx->progress(int(25 * ($i + 1) / @selected), 'Verifica file TXT');
            }
        }
        1;
    };
    my $error = $@;
    unless ($ok) {
        $db->disconnect;
        die $error;
    }
    return ($db, \@input);
}

sub calibration_candidate ($self, $values) {
    return $values->[1] > 10 && $values->[6] >= 113 && $values->[6] <= 115;
}

sub calibration_review ($self, $params, $input) {
    my @candidates;
    my @columns = qw(time duration duration_10 counter leq leq_10 sel sel_10 lmax symmetry);
    for my $i (0 .. $#$input) {
        my $file = $input->[$i];
        for my $event (@{$file->{events}}) {
            my $v = $event->{values};
            next unless $self->calibration_candidate($v);
            push @candidates, {
                id => "$i:$event->{line}", file => $file->{name}, sha256 => $file->{sha256},
                station => $file->{station}, station_id => $file->{station_id},
                station_name => $file->{station_name}, line => $event->{line},
                values => $v, source => $event->{source},
                original => {map { $columns[$_] => $event->{source}[$_] } 0 .. $#columns},
                interpreted => {datetime => $v->[0], duration => $v->[1], leq => $v->[2],
                    leq_10 => $v->[3], sel => $v->[4], sel_10 => $v->[5], lmax => $v->[6]},
            };
        }
    }
    my $strings = sub ($values) { return [map { sprintf '%s', $_ // '' } @$values] };
    my $identity = exists $params->{imports}
        ? [$strings->([$ENV{MYSQL_HOST} // '', $ENV{MYSQL_PORT} // 3306, @{$params}{qw(database airport)}]),
            [map { $strings->([@{$_}{qw(file station date_from date_to)}]) } @{$params->{imports}}]]
        : [$strings->([$ENV{MYSQL_HOST} // '', $ENV{MYSQL_PORT} // 3306,
            @{$params}{qw(database airport file station date_from date_to)}])];
    my $fingerprint = sha256_hex(encode_json([
        @$identity,
        [map {
            [$strings->([@{$_}{qw(id file sha256 station station_id station_name line)}]),
                $strings->($_->{values}), $strings->($_->{source})]
        } @candidates],
    ]));
    return {candidates => \@candidates, fingerprint => $fingerprint};
}

sub _datetime ($self, $value, $name, $line) {
    ScriptManager::Exception->throw('txt_format', "$name riga $line: data e ora non valide")
        unless $value =~ /\A([1-9]\d{3})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)\z/;
    my ($year, $month, $day, $hour, $minute, $second) = ($1, $2, $3, $4, $5, $6);
    my $epoch = eval { timegm($second, $minute, $hour, $day, $month - 1, $year) };
    ScriptManager::Exception->throw('txt_format', "$name riga $line: data e ora non valide")
        if $@ || !defined $epoch || strftime('%Y-%m-%d %H:%M:%S', gmtime($epoch)) ne $value;
    return $value;
}

1;
