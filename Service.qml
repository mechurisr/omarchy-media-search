import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.Mpris
import Quickshell.Services.Pipewire
import "MediaModel.js" as MediaModel

Item {
  id: root

  property var shell: null
  property string preferredPlayerKey: ""
  property var playerStartedAt: ({})
  property var pendingTrackOsd: null
  property int playSerial: 0

  // ---------------------------------------------------------- autoplay related
  // When on, a locally streamed track that finishes on its own (mpv reaches
  // EOF, not a manual stop/replace) queues the next entry from YouTube's
  // auto-generated "radio" playlist for that video. A Spotify pick instead
  // starts with more by the same artist queued behind it (see playSpotify).
  property bool autoplayRelated: false
  property string lastLocalVideoId: ""
  property var autoplayHistory: []
  // mpv gets one URL per track, so its MPRIS player never offers next or
  // previous. For a track this widget streams, next asks for a related track
  // and previous walks back through the tracks played before it.
  //
  // Ownership travels with the mpv process itself: the URL it was started
  // with carries ownMarker, and mpv reports that URL as xesam:url. So an mpv
  // this widget started is still recognised after a shell restart, while an
  // mpv launched any other way, even on a YouTube URL, never is, and is only
  // ever paused, never quit.
  readonly property string ownMarker: "omarchy-media-search=1"
  property var localBackStack: []

  // Every id playResult accepts is one of these two shapes, wherever it came
  // from (search output, the related mix, IPC), so nothing but the id itself
  // reaches mpv's URL or the Spotify app. Spotify search only returns tracks.
  function isVideoId(id) {
    return /^[A-Za-z0-9_-]{11}$/.test(String(id || ""))
  }

  function isSpotifyTrackUri(id) {
    return /^spotify:track:[A-Za-z0-9]{22}$/.test(String(id || ""))
  }

  function localUrl(id) {
    return "https://www.youtube.com/watch?v=" + id + "&" + ownMarker
  }

  function localVideoId(player) {
    if (!player || player.identity !== "mpv" || !player.metadata) return ""
    var match = /^https:\/\/www\.youtube\.com\/watch\?v=([A-Za-z0-9_-]{11})&omarchy-media-search=1$/.exec(String(player.metadata["xesam:url"] || ""))
    return match ? match[1] : ""
  }

  function isLocalStream(player) {
    return localVideoId(player) !== ""
  }

  function canGoNextFor(player) {
    return !!player && (player.canGoNext || isLocalStream(player))
  }

  function canGoPreviousFor(player) {
    return !!player && (player.canGoPrevious || isLocalStream(player))
  }

  // Like most players, previous restarts a track that has been playing a
  // while, and only steps back from near its start.
  function localPrevious(player) {
    if (player.canSeek && player.position > 5) {
      player.position = 0
      return true
    }
    var stack = localBackStack.slice()
    var id = stack.pop()
    if (!id) {
      if (!player.canSeek) return false
      player.position = 0
      return true
    }
    localBackStack = stack
    return playResult(id, { fromHistory: true, showVideo: watchingLocalVideo })
  }
  // Set right before we intentionally kill playerProc (new pick, explicit
  // stop) so its onExited handler can tell that apart from mpv finishing the
  // file on its own.
  property bool intentionalStop: false

  function rememberAutoplayHistory(id) {
    var hist = autoplayHistory.slice()
    hist.push(id)
    if (hist.length > 6) hist.splice(0, hist.length - 6)
    autoplayHistory = hist
  }

  // Repeat (MPRIS LoopStatus: Track) makes mpv loop the same file forever,
  // so it never reaches EOF and autoplay would never get a chance to fire.
  // The two are mutually exclusive: turning one on clears the other.
  function toggleAutoplayRelated() {
    autoplayRelated = !autoplayRelated
    if (autoplayRelated) clearRepeatOnActivePlayer()
  }

  function clearRepeatOnActivePlayer() {
    var p = activePlayer
    if (p && p.loopSupported && p.loopState === MprisLoopState.Track)
      p.loopState = MprisLoopState.None
  }

  function handleRelatedOutput(raw) {
    var lines = String(raw || "").split("\n")
    var skip = {}
    for (var i = 0; i < autoplayHistory.length; i++) skip[autoplayHistory[i]] = true
    for (var j = 0; j < lines.length; j++) {
      var id = lines[j].trim()
      if (isVideoId(id) && !skip[id]) {
        playResult(id, { showVideo: watchingLocalVideo })
        return
      }
    }
    showOsd("No related track found", "media", null)
  }

  function playRelated(seedId) {
    if (!seedId) return
    showOsd("Finding related track…", "media", null)
    relatedProc.running = false
    relatedProc.seedId = seedId
    Qt.callLater(function() { relatedProc.running = true })
  }

  Process {
    id: relatedProc
    property string seedId: ""
    // YouTube's own auto-generated "radio" mix for this video. The seed
    // itself is usually the first entry, which handleRelatedOutput skips via
    // autoplayHistory.
    // A mix runs to hundreds of entries, and listing them all takes 10-25s.
    // The first few are enough to step past autoplayHistory (at most 6).
    command: ["yt-dlp", "--flat-playlist", "--no-warnings", "--ignore-config",
              "--playlist-items", "1:15",
              "--print", "%(id)s",
              "https://www.youtube.com/watch?v=" + seedId + "&list=RD" + seedId]

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.handleRelatedOutput(text)
    }

    onExited: function(exitCode) {
      if (exitCode !== 0) root.showOsd("Related track lookup failed", "media", null)
    }
  }

  // ---------------------------------------------------------- search & play
  // Search runs yt-dlp against YouTube; the pick is streamed by mpv, which
  // registers on MPRIS via /etc/mpv/scripts/mpris.so. That means the picked
  // track flows back through this same service as an ordinary player, so the
  // bar widget's now-playing readout and transport controls need no special
  // casing for locally started playback.
  readonly property int searchLimit: 8
  property string searchQuery: ""
  property var searchResults: []
  property bool searching: false
  property string searchError: ""

  // "youtube" or "spotify". Results carry their provider, and a Spotify
  // result's id is its spotify: URI, so playResult routes on the id alone.
  property string searchProvider: "youtube"

  function setSearchProvider(provider) {
    var p = provider === "spotify" ? "spotify" : "youtube"
    if (p === searchProvider) return
    searchProvider = p
    if (p === "spotify") refreshSpotifyStatus()
    // Results from the other provider are meaningless under the new one.
    if (searchQuery) search(searchQuery)
  }

  function search(query) {
    var q = String(query || "").trim()
    searchQuery = q
    searchError = ""
    // Drop any in-flight query before starting the next one: restarting while
    // running would otherwise leave the old process to overwrite our results.
    searchProc.running = false
    spotifySearchProc.running = false
    if (!q) {
      searchResults = []
      searching = false
      return
    }
    searchResults = []

    if (searchProvider === "spotify" && !spotifyConnected) {
      openSpotifySearch(q)
      return
    }

    searching = true
    var proc = searchProvider === "spotify" ? spotifySearchProc : searchProc
    proc.query = q
    Qt.callLater(function() { if (root.searchQuery === q) proc.running = true })
  }

  function clearSearch() {
    searchProc.running = false
    spotifySearchProc.running = false
    searchQuery = ""
    searchResults = []
    searching = false
    searchError = ""
  }

  // Set while waiting for mpv to claim its MPRIS bus, holding the player keys
  // that existed beforehand so the newcomer can be identified.
  property var localPlaybackPending: null

  // options: fromHistory (a step back, so it is not pushed onto the back
  // stack again), showVideo (open an mpv video window instead of streaming
  // audio only) and startAt (seconds into the track).
  function playResult(resultId, options) {
    var opts = options || ({})
    var id = String(resultId || "").trim()
    if (!id) return false
    if (isSpotifyTrackUri(id)) return playSpotify(id)
    if (!isVideoId(id)) return false

    var current = localVideoId(activePlayer) || lastLocalVideoId
    if (!opts.fromHistory && current && current !== id) {
      var stack = localBackStack.slice()
      stack.push(current)
      if (stack.length > 20) stack.splice(0, stack.length - 20)
      localBackStack = stack
    }

    var before = ({})
    for (var i = 0; i < players.length; i++) {
      var key = playerKey(players[i])
      if (key) before[key] = true
    }
    localPlaybackPending = { before: before, attempts: 0 }

    // Silence the current source first. mpv opens its own audio stream, so
    // without this the picked track plays on top of whatever was already
    // going instead of replacing it.
    // An mpv this widget started before a shell restart is no longer
    // playerProc, so it would only pause and linger: it is quit instead.
    // Any other player, mpv included, is only paused.
    if (isLocalStream(activePlayer) && !playerProc.running) {
      if (activePlayer.canQuit) activePlayer.quit()
      else activePlayer.stop()
    }
    else pausePlayer(activePlayer)

    // Only mark this an "intentional" stop if there's actually a running
    // process to kill — that's the only case onExited will fire and consume
    // the flag. Setting it unconditionally left it stuck at true forever
    // whenever there was nothing to kill (e.g. the very first track, or any
    // track started after the previous one had already ended on its own),
    // which made every later natural end look "intentional" and silently
    // disabled autoplay for good.
    if (playerProc.running) intentionalStop = true
    playerProc.running = false
    playerProc.videoId = id
    playerProc.showVideo = !!opts.showVideo
    playerProc.startAt = Math.max(0, Number(opts.startAt) || 0)
    lastLocalVideoId = id
    rememberAutoplayHistory(id)
    Qt.callLater(function() { playerProc.running = true })
    localPlayerTimer.restart()
    return true
  }

  // Promote the player mpv just registered to the active source, so the bar
  // shows the track the user picked rather than the one it paused.
  function adoptLocalPlayer() {
    var pending = localPlaybackPending
    if (!pending) return

    for (var i = 0; i < players.length; i++) {
      var key = playerKey(players[i])
      if (!key) continue
      // Spotify is usually already on the bus, so it is found by name instead
      // of by being new.
      if (pending.match ? key.toLowerCase().indexOf(pending.match) === -1 : pending.before[key]) continue
      preferredPlayerKey = key
      localPlaybackPending = null
      localPlayerTimer.stop()
      return
    }

    // mpv resolves the stream before claiming the bus, which takes a few
    // seconds on a cold DNS cache. Give up rather than poll forever.
    pending.attempts = pending.attempts + 1
    if (pending.attempts > 80) {
      localPlaybackPending = null
      localPlayerTimer.stop()
      return
    }
    localPlaybackPending = pending
    localPlayerTimer.restart()
  }

  Timer {
    id: localPlayerTimer
    interval: 250
    repeat: false
    onTriggered: root.adoptLocalPlayer()
  }

  function stopPlayback() {
    // Same guard as playResult: only latch the flag when there's a running
    // process whose onExited will actually consume it.
    if (playerProc.running) intentionalStop = true
    playerProc.running = false
  }

  readonly property bool localAudioPlaying: playerProc.running && !playerProc.showVideo
    && lastLocalVideoId !== ""
  // Next and previous keep a video window open rather than dropping back to
  // audio only.
  readonly property bool watchingLocalVideo: playerProc.running && playerProc.showVideo

  function watchVideo(videoId) {
    var id = String(videoId || "").trim()
    if (!isVideoId(id)) return false
    return playResult(id, { showVideo: true })
  }

  function watchCurrentVideo() {
    if (!localAudioPlaying) return false
    var position = localVideoId(activePlayer) === lastLocalVideoId
      && activePlayer.positionSupported ? activePlayer.position : 0
    return playResult(lastLocalVideoId, { showVideo: true, startAt: position })
  }

  function formatDuration(total) {
    var secs = Math.max(0, Math.round(Number(total) || 0))
    if (secs === 0) return ""
    var mins = Math.floor(secs / 60)
    var rest = secs % 60
    return mins + ":" + (rest < 10 ? "0" + rest : String(rest))
  }

  function applySearchOutput(raw, provider) {
    var lines = String(raw || "").split("\n")
    var out = []
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i]
      if (!line || !line.trim()) continue
      // Tab-separated because titles routinely contain every other separator.
      var parts = line.split("\t")
      if (parts.length < 2 || !parts[0]) continue
      out.push({
        provider: provider,
        id: parts[0],
        title: parts[1] || parts[0],
        uploader: parts.length > 2 ? parts[2] : "",
        duration: root.formatDuration(parts.length > 3 ? parts[3] : 0)
      })
    }
    searchResults = out
  }

  Process {
    id: searchProc
    property string query: ""
    command: ["yt-dlp", "--flat-playlist", "--no-warnings", "--ignore-config",
              "--print", "%(id)s\t%(title)s\t%(uploader)s\t%(duration)s",
              "ytsearch" + root.searchLimit + ":" + query]

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (root.searchProvider === "youtube") root.applySearchOutput(text, "youtube")
    }

    // Switching provider mid-search kills this process, and its exit arrives
    // after the other provider's search has started. Left unguarded it would
    // stamp "Search failed" over that provider's results.
    onExited: function(exitCode) {
      if (root.searchProvider !== "youtube") return
      root.searching = false
      if (exitCode !== 0 && root.searchResults.length === 0) root.searchError = "Search failed"
      else if (root.searchResults.length === 0) root.searchError = "No results"
    }
  }

  // ---------------------------------------------------------- spotify
  // All Web API traffic goes through spotify-helper, which keeps the OAuth
  // token out of the shell. Connected (a login on file) means in-panel search
  // and Spotify Connect playback, which needs Premium. Anything short of that
  // falls back to handing the query or track URI to the Spotify app itself.
  readonly property string spotifyHelper: decodeURIComponent(
    Qt.resolvedUrl("spotify-helper").toString().replace(/^file:\/\//, ""))
  readonly property int spotifyExitNotConnected: 2
  readonly property int spotifyExitPremiumRequired: 3
  readonly property int spotifyExitNoDevice: 4
  property bool spotifyConnected: false

  function refreshSpotifyStatus() {
    spotifyStatusProc.running = false
    Qt.callLater(function() { spotifyStatusProc.running = true })
  }

  function connectSpotify() {
    Quickshell.execDetached(["xdg-terminal-exec", spotifyHelper, "login"])
  }

  function openSpotify(uri) {
    Quickshell.execDetached(uri ? [spotifyHelper, "open", uri] : [spotifyHelper, "open"])
  }

  function openSpotifySearch(query) {
    openSpotify("spotify:search:" + query)
    searchError = "Opened in Spotify. Connect Spotify to see results here."
  }

  function playSpotify(uri) {
    // mpv is ours to stop outright; anything else just gets paused so the
    // pick replaces it instead of playing on top.
    stopPlayback()
    var current = activePlayer
    if (current && playerKey(current).toLowerCase().indexOf("spotify") === -1) pausePlayer(current)

    if (!spotifyConnected) {
      openSpotify(uri)
    } else {
      spotifyPlayProc.running = false
      spotifyPlayProc.uri = uri
      spotifyPlayProc.related = autoplayRelated
      Qt.callLater(function() { spotifyPlayProc.running = true })
    }
    localPlaybackPending = { match: "spotify", attempts: 0 }
    localPlayerTimer.restart()
    return true
  }

  Process {
    id: spotifyStatusProc
    command: [root.spotifyHelper, "status"]
    onExited: function(exitCode) { root.spotifyConnected = exitCode === 0 }
  }

  Process {
    id: spotifySearchProc
    property string query: ""
    command: [root.spotifyHelper, "search", query, String(root.searchLimit)]

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (root.searchProvider === "spotify") root.applySearchOutput(text, "spotify")
    }

    // Same guard as the YouTube search: ignore a run killed by a provider switch.
    onExited: function(exitCode) {
      if (root.searchProvider !== "spotify") return
      root.searching = false
      if (exitCode === root.spotifyExitNotConnected) {
        root.spotifyConnected = false
        root.openSpotifySearch(query)
      } else if (exitCode !== 0 && root.searchResults.length === 0) root.searchError = "Spotify search failed"
      else if (root.searchResults.length === 0) root.searchError = "No results"
    }
  }

  Process {
    id: spotifyPlayProc
    property string uri: ""
    // Autoplay for Spotify means queueing more by the same artist behind the
    // pick up front: Spotify handles the transitions, so unlike the mpv path
    // there is no end-of-track to watch for.
    property bool related: false
    command: related ? [root.spotifyHelper, "play", uri, "--related"] : [root.spotifyHelper, "play", uri]

    // Every failure still gets the track playing where it can: OpenUri on the
    // desktop app plays a track URI without the Web API, and without Premium.
    onExited: function(exitCode) {
      if (exitCode === 0) return
      if (exitCode === root.spotifyExitNotConnected) {
        root.spotifyConnected = false
      } else if (exitCode === root.spotifyExitPremiumRequired) {
        root.showOsd("Spotify Premium required. Opening in Spotify", "media", null)
      } else if (exitCode === root.spotifyExitNoDevice) {
        root.showOsd("No Spotify device. Opening Spotify", "media", null)
      } else {
        root.showOsd("Spotify playback failed", "media", null)
      }
      root.openSpotify(uri)
    }
  }

  Process {
    id: playerProc
    property string videoId: ""
    property bool showVideo: false
    property real startAt: 0
    // mpv autoloads the MPRIS script from /etc/mpv/scripts, so no --script
    // flag is needed for this player to appear in Mpris.players.
    command: ["mpv", "--no-terminal", showVideo ? "--force-window=yes" : "--no-video",
              "--start=" + startAt, root.localUrl(videoId)]

    // Fires both when mpv reaches EOF on its own and when we kill it
    // ourselves (new pick, explicit stop). intentionalStop tells those apart
    // so autoplay only kicks in on a genuine natural end.
    onExited: function(exitCode) {
      var wasIntentional = root.intentionalStop
      root.intentionalStop = false
      if (wasIntentional) return
      // Closing a video window is an intentional end from the viewer's point
      // of view; do not launch the next audio track behind their back.
      if (showVideo) return
      if (root.autoplayRelated && root.lastLocalVideoId) root.playRelated(root.lastLocalVideoId)
    }
  }

  readonly property var players: Mpris.players ? Mpris.players.values : []
  readonly property var nodes: Pipewire.nodes ? Pipewire.nodes.values : []
  readonly property var playbackStreams: {
    var list = []
    for (var i = 0; i < nodes.length; i++) {
      var n = nodes[i]
      if (n && n.isStream && isPlaybackStream(n) && n.audio) list.push(n)
    }
    return list
  }
  readonly property var sourcePlayers: orderedSourcePlayers()
  readonly property var sourceCyclePlayers: orderedCycleSourcePlayers()
  readonly property var activePlayer: selectActivePlayer()
  readonly property bool hasMedia: activePlayer !== null && (activePlayer.trackTitle || activePlayer.trackArtist)
  readonly property string title: activePlayer ? (activePlayer.trackTitle || "") : ""
  readonly property string artist: activePlayer ? (activePlayer.trackArtist || "") : ""
  readonly property string album: activePlayer && activePlayer.trackAlbum ? activePlayer.trackAlbum : ""
  readonly property string artUrl: activePlayer && activePlayer.trackArtUrl ? activePlayer.trackArtUrl : ""

  // ---------------------------------------------------------- cover art
  // What the panel's Image actually loads: always a small PPM written by
  // art-helper, never the player's own image. The helper downloads a remote
  // URL with a size and time cap, and decodes both remote and local art in its
  // own memory-limited process, since a small file can still expand to
  // gigabytes while Qt decodes it inside the shell. Any other scheme gets no art.
  readonly property string artHelper: decodeURIComponent(
    Qt.resolvedUrl("art-helper").toString().replace(/^file:\/\//, ""))
  property string artSource: ""

  onArtUrlChanged: resolveArt()

  function resolveArt() {
    var url = artUrl
    artFetchProc.running = false
    artSource = ""
    var mode = url.indexOf("file://") === 0 ? "local" : /^https?:\/\//i.test(url) ? "fetch" : ""
    if (!mode) return
    artFetchProc.mode = mode
    artFetchProc.url = url
    Qt.callLater(function() { artFetchProc.running = true })
  }

  Process {
    id: artFetchProc
    property string mode: "fetch"
    property string url: ""
    command: [root.artHelper, mode, url]

    // The helper echoes the URL back, so a run that finishes after the track
    // has already moved on cannot put the old cover up.
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var line = text.trim()
        var tab = line.indexOf("\t")
        if (tab > 0 && line.slice(tab + 1) === root.artUrl) root.artSource = "file://" + line.slice(0, tab)
      }
    }
  }
  readonly property string identity: activePlayer ? (activePlayer.identity || activePlayer.desktopEntry || "") : ""

  function isProxyPlayer(player) {
    return MediaModel.isProxyPlayer(player)
  }

  function hasMetadata(player) {
    return MediaModel.hasMetadata(player)
  }

  function hasTrackMetadata(player) {
    return MediaModel.hasTrackMetadata(player)
  }

  function playerCanControl(player) {
    return MediaModel.playerCanControl(player)
  }

  function canHandleAction(player, action) {
    return MediaModel.canHandleAction(player, action)
  }

  function canCycleSource(player) {
    return MediaModel.canCycleSource(player)
  }

  function nodeProps(node) {
    return MediaModel.nodeProps(node)
  }

  function isPlaybackStream(node) {
    return MediaModel.isPlaybackStream(node)
  }

  function streamLabelKey(label) {
    return MediaModel.streamLabelKey(label)
  }

  function rawStreamLabel(node) {
    return MediaModel.rawStreamLabel(node)
  }

  function playerAppLabel(player) {
    return MediaModel.playerAppLabel(player)
  }

  function playerHasPlaybackStream(player) {
    return MediaModel.playerHasPlaybackStream(player, playbackStreams)
  }

  function playerKey(player) {
    return MediaModel.playerKey(player)
  }

  function playerForKey(key) {
    if (!key) return null
    for (var i = 0; i < players.length; i++) {
      var p = players[i]
      if (playerKey(p) === key) return p
    }
    return null
  }

  function playerOrder(player, fallback) {
    var key = playerKey(player)
    var value = key ? playerStartedAt[key] : undefined
    return value === undefined ? fallback : value
  }

  function syncPlayingOrder() {
    var next = {}
    var alive = {}
    var serial = playSerial

    for (var i = 0; i < players.length; i++) {
      var p = players[i]
      var key = playerKey(p)
      if (!key) continue

      alive[key] = true
      if (!p.isPlaying) continue

      if (playerStartedAt[key] === undefined) {
        serial += 1
        next[key] = serial
      } else {
        next[key] = playerStartedAt[key]
      }
    }

    if (preferredPlayerKey && !alive[preferredPlayerKey]) preferredPlayerKey = ""

    playSerial = serial
    playerStartedAt = next
  }

  function orderedSourcePlayers() {
    var list = []
    for (var i = 0; i < players.length; i++) {
      var p = players[i]
      if (hasMetadata(p)) list.push(p)
    }

    list.sort(function(a, b) {
      if (!!a.isPlaying !== !!b.isPlaying) return a.isPlaying ? -1 : 1
      if (isProxyPlayer(a) !== isProxyPlayer(b)) return isProxyPlayer(a) ? 1 : -1
      if (a.isPlaying && b.isPlaying) {
        var orderDelta = playerOrder(a, 1000) - playerOrder(b, 1000)
        if (orderDelta !== 0) return orderDelta
      }
      return labelFor(a).localeCompare(labelFor(b))
    })

    return list
  }

  function orderedCycleSourcePlayers() {
    var list = []
    for (var i = 0; i < players.length; i++) {
      var p = players[i]
      if (canCycleSource(p)) list.push(p)
    }

    list.sort(function(a, b) {
      if (isProxyPlayer(a) !== isProxyPlayer(b)) return isProxyPlayer(a) ? 1 : -1
      return labelFor(a).localeCompare(labelFor(b))
    })

    return list
  }

  function oldestPlayingPlayer(requirePlaybackStream) {
    var oldest = null
    var oldestOrder = 0
    var playingProxy = null
    var proxyOrder = 0

    for (var i = 0; i < players.length; i++) {
      var p = players[i]
      if (!p) continue

      var proxyPlayer = isProxyPlayer(p)
      if (p.isPlaying) {
        if (requirePlaybackStream && !playerHasPlaybackStream(p)) continue

        var order = playerOrder(p, i + 1000)
        if (!proxyPlayer && (!oldest || order < oldestOrder)) {
          oldest = p
          oldestOrder = order
        } else if (proxyPlayer && (!playingProxy || order < proxyOrder)) {
          playingProxy = p
          proxyOrder = order
        }
      }
    }

    return oldest || playingProxy || null
  }

  function selectActivePlayer() {
    var preferred = null
    for (var i = 0; i < players.length; i++) {
      var p = players[i]
      if (p && preferredPlayerKey && playerKey(p) === preferredPlayerKey && hasMetadata(p)) preferred = p
    }

    if (preferred && preferred.isPlaying) return preferred
    return oldestPlayingPlayer(true) || oldestPlayingPlayer(false) || MediaModel.idlePlayer(players, preferred, playerHasPlaybackStream)
  }

  function labelFor(player) {
    return MediaModel.labelFor(player)
  }

  function osdMessage(player, fallback) {
    return MediaModel.osdMessage(player, fallback)
  }

  function showOsd(actionLabel, iconName, player) {
    if (!shell) return
    shell.summon("omarchy.osd", JSON.stringify({
      icon: iconName || "media",
      message: osdMessage(player || activePlayer, actionLabel)
    }))
  }

  // Shows the track a skip lands on, then keeps following the player for a while: quick skips
  // in a row land one track at a time. A skip that changed nothing by the time it expires,
  // like the last track of a queue, still gets its OSD.
  function checkPendingTrackOsd(expired) {
    var skip = pendingTrackOsd
    if (!skip) return

    if (MediaModel.skipLanded(skip, skip.player) || (expired && !skip.shown)) {
      showOsd(skip.actionLabel, skip.iconName, skip.player)
      skip.message = osdMessage(skip.player, "")
      skip.shown = true
      trackOsdTimeout.restart()
    } else if (expired) {
      pendingTrackOsd = null
    }
  }

  function selectPlayer(key) {
    var player = playerForKey(key)
    if (!player || !hasMetadata(player)) return false
    preferredPlayerKey = playerKey(player)
    return true
  }

  function playPlayer(player) {
    if (!player) return false
    if (player.canPlay) {
      player.play()
      return true
    }
    return false
  }

  function pausePlayer(player) {
    if (!player) return false
    if (player.canPause) {
      player.pause()
      return true
    }
    if (player.canTogglePlaying && player.isPlaying) {
      player.togglePlaying()
      return true
    }
    return false
  }

  function switchSource(delta, transferPlayback, showFeedback) {
    var list = sourceCyclePlayers
    if (!list || list.length === 0) return false

    var activeKey = playerKey(activePlayer)
    var index = 0
    for (var i = 0; i < list.length; i++) {
      if (playerKey(list[i]) === activeKey) {
        index = i
        break
      }
    }

    index = (index + delta + list.length) % list.length
    var current = activePlayer
    var next = list[index]
    var currentWasPlaying = current && current.isPlaying
    var currentKey = playerKey(current)
    var nextKey = playerKey(next)

    preferredPlayerKey = nextKey

    if (transferPlayback && currentWasPlaying && next && nextKey !== currentKey) {
      var nextWasPlaying = next.isPlaying
      var nextStarted = nextWasPlaying || playPlayer(next)
      if (nextStarted) pausePlayer(current)
    }

    // A skip still landing on the old source must not cover the new one's OSD.
    pendingTrackOsd = null
    if (showFeedback !== false) Qt.callLater(function() {
      root.showOsd("Source", "media-source", next)
    })

    return true
  }

  function playerForAction(action, targetKey) {
    var targeted = playerForKey(targetKey)
    if (targeted) return targeted

    if (action === "pause" || action === "playPause") {
      var oldest = oldestPlayingPlayer(true) || oldestPlayingPlayer(false)
      if (oldest) return oldest
    }

    if (canHandleAction(activePlayer, action)) return activePlayer

    var list = sourcePlayers
    for (var i = 0; i < list.length; i++) {
      if (canHandleAction(list[i], action)) return list[i]
    }

    return activePlayer
  }

  function runAction(action, showFeedback, targetKey) {
    var player = playerForAction(action, targetKey)
    var key = playerKey(player)
    var actionLabel = "Play/pause"
    var iconName = "media"
    var before = { player: player, message: osdMessage(player, ""), wasPlaying: !!(player && player.isPlaying), shown: false }
    var handled = false
    // A local skip starts a new mpv, which shows its own track when it lands.
    var localSkip = false

    if (action === "next") {
      actionLabel = "Next"
      iconName = "media-next"
      if (player && player.canGoNext) {
        player.next()
        handled = true
      } else if (isLocalStream(player)) {
        playRelated(localVideoId(player))
        handled = true
        localSkip = true
      }
    } else if (action === "previous") {
      actionLabel = "Previous"
      iconName = "media-previous"
      if (player && player.canGoPrevious) {
        player.previous()
        handled = true
      } else if (isLocalStream(player)) {
        handled = localPrevious(player)
        localSkip = handled
      }
    } else if (action === "play") {
      actionLabel = "Play"
      iconName = "media-play"
      if (player && player.canPlay) {
        player.play()
        handled = true
      } else if (player && player.canTogglePlaying && !player.isPlaying) {
        player.togglePlaying()
        handled = true
      }
    } else if (action === "pause") {
      actionLabel = "Pause"
      iconName = "media-pause"
      if (player && player.canPause) {
        player.pause()
        handled = true
      } else if (player && player.canTogglePlaying && player.isPlaying) {
        player.togglePlaying()
        handled = true
      }
    } else if (action === "playPause") {
      actionLabel = player && player.isPlaying ? "Pause" : "Play"
      iconName = player && player.isPlaying ? "media-pause" : "media-play"
      if (player && player.isPlaying && player.canPause) {
        player.pause()
        handled = true
      } else if (player && !player.isPlaying && player.canPlay) {
        player.play()
        handled = true
      } else if (player && player.canTogglePlaying) {
        player.togglePlaying()
        handled = true
      }
    }

    if (handled && key) preferredPlayerKey = key
    if (showFeedback === false) return handled
    if (localSkip) {
      pendingTrackOsd = null
      return handled
    }

    // A skip pressed while an earlier one is still landing reads the player mid-skip, and the
    // player can refuse it, so it joins the earlier one and keeps what that one knew.
    var skip = action === "next" || action === "previous"
    var earlier = pendingTrackOsd && pendingTrackOsd.player === player ? pendingTrackOsd : null
    if (skip && (handled || earlier)) {
      var pending = earlier || before
      pending.actionLabel = actionLabel
      pending.iconName = iconName
      pendingTrackOsd = pending
      trackOsdTimeout.restart()
    } else {
      // Any other action ends the skip: a pause would leave it waiting on a player to play.
      pendingTrackOsd = null
      Qt.callLater(function() { root.showOsd(actionLabel, iconName, player) })
    }
    return handled
  }

  // Recompute play-order reactively instead of polling every 500ms.
  // syncPlayingOrder only depends on the set of players and each player's
  // isPlaying state: onPlayersChanged covers players appearing/disappearing,
  // and the Instantiator wires isPlayingChanged for each live player.
  Component.onCompleted: {
    root.syncPlayingOrder()
    root.refreshSpotifyStatus()
  }
  onPlayersChanged: {
    root.syncPlayingOrder()
    // Catch the new mpv bus as soon as it appears instead of on the next tick.
    if (root.localPlaybackPending) root.adoptLocalPlayer()
  }

  Instantiator {
    model: root.players
    delegate: Connections {
      required property var modelData
      target: modelData
      function onIsPlayingChanged() { root.syncPlayingOrder() }
    }
  }

  // A skip OSD waits on its player's own changes. A browser sends a track's title, artist
  // and playing state apart, title first, so a burst of them is read once it settles.
  Connections {
    target: root.pendingTrackOsd ? root.pendingTrackOsd.player : null
    enabled: trackOsdTimeout.running
    function onTrackTitleChanged() { trackOsdSettle.restart() }
    function onTrackArtistChanged() { trackOsdSettle.restart() }
    function onIsPlayingChanged() { trackOsdSettle.restart() }
  }

  Timer {
    id: trackOsdSettle
    interval: 40
    onTriggered: root.checkPendingTrackOsd(!trackOsdTimeout.running)
  }

  Timer {
    id: trackOsdTimeout
    interval: 1200
    // Let a metadata burst that started before expiry settle first.
    onTriggered: if (!trackOsdSettle.running) root.checkPendingTrackOsd(true)
  }

  PwObjectTracker { objects: root.playbackStreams }

  function statusJson() {
    var p = activePlayer
    return JSON.stringify({
      hasPlayer: p !== null,
      hasMedia: root.hasMedia,
      playing: p ? !!p.isPlaying : false,
      identity: p ? (p.identity || "") : "",
      desktopEntry: p ? (p.desktopEntry || "") : "",
      title: p ? (p.trackTitle || "") : "",
      artist: p ? (p.trackArtist || "") : "",
      album: p && p.trackAlbum ? p.trackAlbum : "",
      artUrl: p && p.trackArtUrl ? p.trackArtUrl : "",
      canGoNext: p ? !!p.canGoNext : false,
      canGoPrevious: p ? !!p.canGoPrevious : false,
      canTogglePlaying: p ? !!p.canTogglePlaying : false
    })
  }

  IpcHandler {
    target: "media"

    function status(): string {
      return root.statusJson()
    }

    function playPause(): string {
      return root.runAction("playPause", true) ? "ok" : "unhandled"
    }

    function next(): string {
      return root.runAction("next", true) ? "ok" : "unhandled"
    }

    function previous(): string {
      return root.runAction("previous", true) ? "ok" : "unhandled"
    }

    function play(): string {
      return root.runAction("play", true) ? "ok" : "unhandled"
    }

    function pause(): string {
      return root.runAction("pause", true) ? "ok" : "unhandled"
    }

    function sourceNext(): string {
      return root.switchSource(1, false, true) ? "ok" : "unhandled"
    }

    function sourcePrevious(): string {
      return root.switchSource(-1, false, true) ? "ok" : "unhandled"
    }

    function sourceSwitch(): string {
      return root.switchSource(1, true, true) ? "ok" : "unhandled"
    }

    function sourceSwitchPrevious(): string {
      return root.switchSource(-1, true, true) ? "ok" : "unhandled"
    }

    function search(query: string): string {
      root.search(query)
      return "ok"
    }

    function provider(name: string): string {
      root.setSearchProvider(name)
      return root.searchProvider
    }

    function results(): string {
      return JSON.stringify({
        query: root.searchQuery,
        provider: root.searchProvider,
        searching: root.searching,
        error: root.searchError,
        results: root.searchResults
      })
    }

    function playId(id: string): string {
      return root.playResult(id) ? "ok" : "unhandled"
    }

    function stop(): string {
      root.stopPlayback()
      return "ok"
    }

    function ping(): string {
      return "ok"
    }
  }
}
