package ScriptManager::Command::CaricaEventiCMP;
use Mojo::Base -base, -signatures;

use ScriptManager::Exception;
use ScriptManager::Service::EventiCMP;

has [qw(logger process_runner)];
has eventi => sub { ScriptManager::Service::EventiCMP->new };

sub run ($self, $ctx, $params) {
    my ($db, $input) = $self->eventi->prepare_import($params, $ctx);
    my $review = $self->eventi->calibration_review($params, $input);
    my %candidates = map { $_->{id} => $_ } @{$review->{candidates}};
    my %excluded;
    for my $id (@{$params->{exclusions} // []}) {
        ScriptManager::Exception->throw('invalid_calibration_review', 'Esclusione non valida o duplicata')
            if !$candidates{$id} || $excluded{$id}++;
    }
    ScriptManager::Exception->throw('calibration_review_required', 'Esaminare i sospetti di calibrazione prima dell importazione')
        if (@{$review->{candidates}} || defined $params->{review_hash})
        && ($params->{review_hash} // '') ne $review->{fingerprint};

    my $indexes = $db->selectall_arrayref(
        'SELECT INDEX_NAME, COLUMN_NAME, SEQ_IN_INDEX, SUB_PART FROM information_schema.STATISTICS '
        . 'WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ? AND NON_UNIQUE = 0 ORDER BY INDEX_NAME, SEQ_IN_INDEX',
        {Slice => {}}, $params->{database}, 'st_eventi_cmp');
    my %indexes;
    for my $index (@$indexes) {
        push @{$indexes{$index->{INDEX_NAME}}}, defined $index->{SUB_PART} ? '' : lc($index->{COLUMN_NAME} // '');
    }
    my $unique = grep { join(',', @$_) eq 'id_centralina_cmp,data_ora,durata,leq' } values %indexes;
    my $locked = 0;
    my ($inserted, $duplicates, $skipped, $total) = (0, 0, 0, 0);
    $total += @{$_->{events}} for @$input;
    my $ok = eval {
        $ctx->check_cancel;
        $db->do(q{SET SESSION sql_mode = CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'STRICT_ALL_TABLES')});
        unless ($unique) {
            $db->do('LOCK TABLES st_eventi_cmp WRITE');
            $locked = 1;
            $ctx->log(warning => 'Indice univoco eventi assente: controllo duplicati sotto lock MySQL');
        }
        my $find = $db->prepare('SELECT row_id FROM st_eventi_cmp '
            . 'WHERE id_centralina_cmp = ? AND Data_ora = ? AND Durata = ? AND Leq = ? LIMIT 1');
        my $insert = $db->prepare('INSERT INTO st_eventi_cmp '
            . '(id_centralina_cmp, Data_ora, Durata, Leq, Leq_10, Sel, Sel_10, LMax) VALUES (?, ?, ?, ?, ?, ?, ?, ?)');
        my $done = 0;
        $ctx->log(warning => 'Scritture AutoCommit: errori, timeout o annullamento possono lasciare dati parziali');
        for my $i (0 .. $#$input) {
            my $file = $input->[$i];
            my ($file_inserted, $file_duplicates) = (0, 0);
            for my $event (@{$file->{events}}) {
                if ($done % 100 == 0) {
                    $ctx->check_cancel;
                    $ctx->progress(25 + int(74 * $done / $total), 'Importazione eventi');
                }
                my $id = "$i:$event->{line}";
                if ($excluded{$id}) {
                    $ctx->log(error => "Possibile calibrazione esclusa con approvazione: $file->{name}, riga $event->{line}",
                        operation => 'calibration_excluded', event => $candidates{$id},
                        criterion => 'LMax 113-115 dB inclusi e durata arrotondata > 10 s');
                    $skipped++;
                    $done++;
                    next;
                }
                my $values = $event->{values};
                my @key = ($file->{station}, @$values[0 .. 2]);
                if (!$unique) {
                    $find->execute(@key);
                    if ($find->fetchrow_arrayref) { $duplicates++; $file_duplicates++; $done++; next }
                }
                my $saved = eval { $insert->execute($file->{station}, @$values); 1 };
                my $error = $@;
                unless ($saved) {
                    die $error if ScriptManager::Exception->caught($error);
                    die $error unless ($insert->err // 0) == 1062;
                    $find->execute(@key);
                    die $error unless $find->fetchrow_arrayref;
                    $duplicates++;
                    $file_duplicates++;
                    $done++;
                    next;
                }
                $inserted++;
                $file_inserted++;
                $done++;
            }
            $ctx->log(info => "$file->{name}: $file_inserted inseriti, $file_duplicates duplicati ignorati");
        }
        1;
    };
    my $error = $@;
    if ($locked) {
        my $unlocked = eval { $db->do('UNLOCK TABLES'); 1 };
        my $unlock_error = $@;
        die $error || $unlock_error unless $unlocked;
    }
    $db->disconnect;
    die $error unless $ok;
    $ctx->log(info => "Eventi esaminati: $total; sospetti: " . scalar(@{$review->{candidates}})
        . "; esclusi con approvazione: $skipped");
    $ctx->progress(100, 'Importazione completata');
    return {success => 1, message => "Eventi inseriti: $inserted; duplicati ignorati: $duplicates; esclusi: $skipped"};
}

1;
