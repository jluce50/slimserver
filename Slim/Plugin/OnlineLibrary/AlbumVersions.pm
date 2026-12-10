package Slim::Plugin::OnlineLibrary::AlbumVersions;

# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License, version 2.

use strict;

use Slim::Utils::Strings qw(string);

use constant LIBRARY_ID => 'albumVersions';

# Require the same numbered tracks in both directions. If a streaming album
# matches multiple local copies, leave it visible until a primary is chosen.
my $matches = q{
    WITH album_versions AS (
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

sub registerLibrary {
    Slim::Music::VirtualLibraries->registerLibrary({
        id     => LIBRARY_ID,
        name   => string('PLUGIN_ONLINE_LIBRARY_ALBUM_VERSIONS'),
        string => 'PLUGIN_ONLINE_LIBRARY_ALBUM_VERSIONS',
        sql    => q{INSERT OR IGNORE INTO library_track (library, track)} . $matches . q{
            SELECT '%s', tracks.id FROM tracks
            WHERE NOT EXISTS (SELECT 1 FROM album_versions WHERE online_id = tracks.album)
        },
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
    my $versions = $dbh->selectall_arrayref($matches . q{
        , primary_album AS (
            SELECT COALESCE((SELECT local_id FROM album_versions WHERE online_id = ?), CAST(? AS INTEGER)) AS id
        )
        SELECT albums.id, albums.title, albums.year, albums.extid IS NULL AS is_local,
            (SELECT SUBSTR(url, 1, INSTR(url, ':') - 1) FROM tracks
                WHERE album = albums.id AND audio = 1 LIMIT 1) AS source
        FROM albums
        WHERE albums.id IN (
            SELECT local_id FROM album_versions WHERE local_id = (SELECT id FROM primary_album)
            UNION
            SELECT online_id FROM album_versions WHERE local_id = (SELECT id FROM primary_album)
        )
        ORDER BY is_local DESC, albums.id
    }, { Slice => {} }, $albumId, $albumId);

    $request->addResult('versions', $versions);
    $request->setStatusDone();
}

1;
