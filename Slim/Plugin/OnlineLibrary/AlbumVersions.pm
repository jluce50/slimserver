package Slim::Plugin::OnlineLibrary::AlbumVersions;

# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License, version 2.

use strict;

use Slim::Utils::Cache;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);

use constant LIBRARY_ID => 'albumVersions';

# Require the same numbered tracks in both directions. If a streaming album
# matches multiple local copies, leave it visible until a primary is chosen.
my $automatic = q{
    automatic_versions AS (
        SELECT online.id AS online_id, MIN(local.id) AS local_id
        FROM albums online
        JOIN albums local ON local.extid IS NULL
            AND local.contributor = online.contributor
            AND LOWER(TRIM(local.title)) = LOWER(TRIM(online.title))
        WHERE online.extid IS NOT NULL
            AND EXISTS (SELECT 1 FROM tracks WHERE album = online.id AND audio = 1)
            AND (SELECT COUNT(*) FROM tracks WHERE album = local.id AND audio = 1)
                = (SELECT COUNT(*) FROM tracks WHERE album = online.id AND audio = 1)
            AND NOT EXISTS (
                SELECT COALESCE(NULLIF(disc, 0), 1), tracknum, LOWER(TRIM(title))
                FROM tracks WHERE album = local.id AND audio = 1
                EXCEPT
                SELECT COALESCE(NULLIF(disc, 0), 1), tracknum, LOWER(TRIM(title))
                FROM tracks WHERE album = online.id AND audio = 1
            )
            AND NOT EXISTS (
                SELECT COALESCE(NULLIF(disc, 0), 1), tracknum, LOWER(TRIM(title))
                FROM tracks WHERE album = online.id AND audio = 1
                EXCEPT
                SELECT COALESCE(NULLIF(disc, 0), 1), tracknum, LOWER(TRIM(title))
                FROM tracks WHERE album = local.id AND audio = 1
            )
            AND NOT EXISTS (
                SELECT 1 FROM tracks local_track JOIN tracks online_track
                    ON online_track.album = online.id AND online_track.audio = 1
                    AND COALESCE(NULLIF(online_track.disc, 0), 1) = COALESCE(NULLIF(local_track.disc, 0), 1)
                    AND online_track.tracknum IS local_track.tracknum
                    AND LOWER(TRIM(online_track.title)) = LOWER(TRIM(local_track.title))
                WHERE local_track.album = local.id AND local_track.audio = 1
                    AND local_track.secs > 0 AND online_track.secs > 0
                    AND ABS(local_track.secs - online_track.secs) > 8
            )
        GROUP BY online.id
        HAVING COUNT(*) = 1
    )
};

sub prefs { preferences('plugin.onlinelibrary') }

sub matchingSql {
    my $pairs = prefs()->get('manualAlbumVersions') || {};
    my @keys = sort keys %$pairs;
    my $values = @keys ? 'VALUES ' . join(',', map { '(?,?)' } @keys) : 'SELECT NULL,NULL WHERE 0';
    return ("WITH saved_versions(online_key, anchor_url) AS ($values)," . $automatic . q{
        , manual_versions AS (
            SELECT online.id AS online_id, local.id AS local_id
            FROM saved_versions saved
            JOIN albums online ON online.extid = saved.online_key
            JOIN tracks anchor ON anchor.url = saved.anchor_url AND anchor.audio = 1
            JOIN albums local ON local.id = anchor.album AND local.extid IS NULL
        ), album_versions AS (
            SELECT online_id, local_id, 1 AS manual FROM manual_versions
            UNION ALL
            SELECT online_id, local_id, 0 FROM automatic_versions automatic
            WHERE NOT EXISTS (SELECT 1 FROM manual_versions manual WHERE manual.online_id = automatic.online_id)
        )
    }, map { ($_, $pairs->{$_}) } @keys);
}

sub librarySql {
    my ($matches, @params) = matchingSql();
    return (q{INSERT OR IGNORE INTO library_track (library, track)} . $matches . q{
        SELECT '%s', tracks.id FROM tracks
        WHERE NOT EXISTS (SELECT 1 FROM album_versions WHERE online_id = tracks.album)
    }, \@params);
}

sub registerLibrary {
    my ($sql, $params) = librarySql();
    Slim::Music::VirtualLibraries->registerLibrary({
        id     => LIBRARY_ID,
        name   => string('PLUGIN_ONLINE_LIBRARY_ALBUM_VERSIONS'),
        string => 'PLUGIN_ONLINE_LIBRARY_ALBUM_VERSIONS',
        sql    => $sql,
        params => $params,
    });
}

sub versionsQuery {
    my ($request) = @_;
    my $albumId = $request->getParam('_albumid');
    if (!defined $albumId || $albumId !~ /\A[0-9]+\z/) {
        $request->setStatusBadParams();
        return;
    }

    my $dbh = Slim::Schema->dbh;
    my ($matches, @params) = matchingSql();
    my $versions = $dbh->selectall_arrayref($matches . q{
        , primary_album AS (
            SELECT COALESCE((SELECT local_id FROM album_versions WHERE online_id = ?), CAST(? AS INTEGER)) AS id
        )
        SELECT albums.id, albums.title, albums.year, albums.extid IS NULL AS is_local,
            COALESCE((SELECT manual FROM album_versions WHERE online_id = albums.id), 0) AS manual,
            (SELECT SUBSTR(url, 1, INSTR(url, ':') - 1) FROM tracks
                WHERE album = albums.id AND audio = 1 LIMIT 1) AS source
        FROM albums
        WHERE albums.id IN (
            SELECT local_id FROM album_versions WHERE local_id = (SELECT id FROM primary_album)
            UNION
            SELECT online_id FROM album_versions WHERE local_id = (SELECT id FROM primary_album)
        )
        ORDER BY is_local DESC, albums.id
    }, { Slice => {} }, @params, $albumId, $albumId);

    $request->addResult('versions', $versions);
    $request->addResult('manual_matching', 1);
    my ($isLocal) = $dbh->selectrow_array('SELECT extid IS NULL FROM albums WHERE id = ?', undef, $albumId);
    $request->addResult('is_local', $isLocal) if defined $isLocal;
    $request->setStatusDone();
}

sub changeMatch {
    my ($request, $remove) = @_;
    my $local = $request->getParam('_local');
    my $online = $request->getParam('_online');
    if (!defined $online || $online !~ /\A[0-9]+\z/ || (!$remove && (!defined $local || $local !~ /\A[0-9]+\z/))) {
        $request->setStatusBadParams();
        return;
    }

    my $dbh = Slim::Schema->dbh;
    my ($key) = $dbh->selectrow_array(q{
        SELECT extid FROM albums WHERE id = ? AND extid IS NOT NULL
            AND (SELECT COUNT(*) FROM albums all_versions WHERE all_versions.extid = albums.extid) = 1
    }, undef, $online);
    my ($anchor) = $remove ? () : $dbh->selectrow_array(q{
        SELECT tracks.url FROM tracks JOIN albums ON albums.id = tracks.album
        WHERE albums.id = ? AND albums.extid IS NULL AND tracks.audio = 1
        ORDER BY tracks.url LIMIT 1
    }, undef, $local);
    my %pairs = %{prefs()->get('manualAlbumVersions') || {}};
    if (!defined $key || ($remove ? !exists $pairs{$key} : !defined $anchor)) {
        $request->setStatusBadParams();
        return;
    }

    my $id = Slim::Music::VirtualLibraries->getRealId(LIBRARY_ID);
    my $library = $id && Slim::Music::VirtualLibraries->getLibrary($id);
    if (!$library || Slim::Music::Import->stillScanning()) {
        $request->setStatusBadParams();
        return;
    }
    if ($remove) {
        delete $pairs{$key};
    } else {
        $pairs{$key} = $anchor;
    }
    prefs()->set('manualAlbumVersions', \%pairs);
    ($library->{sql}, $library->{params}) = librarySql();
    Slim::Music::VirtualLibraries->rebuild($id);
    my $cache = Slim::Utils::Cache->new;
    my $prefix = 'newAlbumIds' . Slim::Music::Import->lastScanTime . $id;
    $cache->remove($prefix . $_) for qw(new changed playcount popular recentlyplayed);
    Slim::Control::Queries::wipeCaches();
    $request->addResult('changed', 1);
    $request->setStatusDone();
}

1;
