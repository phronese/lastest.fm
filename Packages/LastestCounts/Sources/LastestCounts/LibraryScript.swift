/// The script that reads the Music library. It only reads, never writes to Music, and never opens Music.
///
/// Counts are read before dates: a play that ends during the read then shows its new date now and its new count next
/// time. The other way round it would look like a count that rose without a new play.
enum LibraryScript {
    // Starts and ends with a newline.
    static let source = """

    const app = Application("Music");
    if (!app.running()) throw new Error("Music is not open");
    const t = app.libraryPlaylists[0].tracks;
    const pid = t.persistentID();
    const count = t.playedCount();
    const played = t.playedDate().map(x => x ? x.getTime()/1000 : null);
    const out = {pid: pid, name: t.name(), artist: t.artist(), album: t.album(), dur: t.duration(),
                 count: count, played: played, cloud: t.cloudStatus()};
    const end = t.persistentID();
    out.same = end.length === pid.length && end.every((x, i) => x === pid[i]);
    JSON.stringify(out);

    """
}
