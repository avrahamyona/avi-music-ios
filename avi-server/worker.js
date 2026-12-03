// Avi Music server: a small Subsonic/OpenSubsonic-compatible API (JSON) in front of YouTube Music search.
// Streaming only: stream requests are redirected to the Avi Music audio engine. Nothing is stored here.
const AUDIO = "https://avi-music-audio.avi-music.workers.dev/audio/";
const YTM = "https://music.youtube.com/youtubei/v1/search?prettyPrint=false";
const SONGS_FILTER = "EgWKAQIIAWoKEAkQBRAKEAMQBA==";

const b64u = (s) => btoa(unescape(encodeURIComponent(s))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const unb64u = (s) => decodeURIComponent(escape(atob(s.replace(/-/g, "+").replace(/_/g, "/"))));

function reply(body, status = 200) {
  const res = { "subsonic-response": { status: "ok", version: "1.16.1", type: "AviMusic", serverVersion: "0.2.0", openSubsonic: true, ...body } };
  return new Response(JSON.stringify(res), { status, headers: { "content-type": "application/json; charset=utf-8", "access-control-allow-origin": "*" } });
}
function fail(code, message) {
  return new Response(JSON.stringify({ "subsonic-response": { status: "failed", version: "1.16.1", type: "AviMusic", openSubsonic: true, error: { code, message } } }),
    { headers: { "content-type": "application/json; charset=utf-8" } });
}

function walk(o, out) {
  if (Array.isArray(o)) { for (const v of o) walk(v, out); return out; }
  if (o && typeof o === "object") {
    if (o.musicResponsiveListItemRenderer) out.push(o.musicResponsiveListItemRenderer);
    for (const k in o) walk(o[k], out);
  }
  return out;
}

function parseDuration(t) {
  const m = /^(?:(\d+):)?(\d+):(\d{2})$/.exec(t || "");
  if (!m) return null;
  return (m[1] ? +m[1] * 3600 : 0) + +m[2] * 60 + +m[3];
}

function coverId(url) { return url ? "c_" + b64u(url) : undefined; }

function toSong(r) {
  const id = r.playlistItemData && r.playlistItemData.videoId;
  if (!id) return null;
  const cols = r.flexColumns || [];
  const title = cols[0]?.musicResponsiveListItemFlexColumnRenderer?.text?.runs?.[0]?.text;
  const runs = (cols[1]?.musicResponsiveListItemFlexColumnRenderer?.text?.runs || []).map((x) => x.text).filter((t) => t.trim() !== "•");
  if (!title) return null;
  const duration = parseDuration(runs[runs.length - 1]);
  const artist = runs[0] || "";
  const album = runs.length >= 3 ? runs[1] : undefined;
  const thumbs = r.thumbnail?.musicThumbnailRenderer?.thumbnail?.thumbnails || [];
  const thumb = thumbs.length ? thumbs[thumbs.length - 1].url : `https://i.ytimg.com/vi/${id}/hqdefault.jpg`;
  return { id, title, album, artist, duration: duration ?? undefined, coverArt: coverId(thumb), suffix: "m4a", contentType: "audio/mp4",
    bitRate: 128, isDir: false, mediaType: "song", type: "music", path: `${artist}/${title}.m4a` };
}

async function searchSongs(q, count, offset) {
  const body = { context: { client: { clientName: "WEB_REMIX", clientVersion: "1.20250101.01.00", hl: "en", gl: "IL" } }, query: q, params: SONGS_FILTER };
  const res = await fetch(YTM, { method: "POST", headers: { "content-type": "application/json", origin: "https://music.youtube.com" }, body: JSON.stringify(body) });
  if (!res.ok) throw new Error("search " + res.status);
  const items = walk(await res.json(), []).map(toSong).filter(Boolean);
  const seen = new Set();
  const uniq = items.filter((s) => (seen.has(s.id) ? false : seen.add(s.id)));
  return uniq.slice(offset, offset + count);
}

async function getSong(id) {
  const res = await fetch("https://www.youtube.com/oembed?format=json&url=" + encodeURIComponent("https://www.youtube.com/watch?v=" + id));
  if (!res.ok) throw new Error("oembed " + res.status);
  const j = await res.json();
  const artist = (j.author_name || "").replace(/ - Topic$/, "");
  return { id, title: j.title, artist, coverArt: coverId(`https://i.ytimg.com/vi/${id}/hqdefault.jpg`), suffix: "m4a", contentType: "audio/mp4", isDir: false, mediaType: "song", type: "music" };
}

export default {
  async fetch(request) {
    const url = new URL(request.url);
    if (request.method === "OPTIONS") return new Response(null, { headers: { "access-control-allow-origin": "*", "access-control-allow-headers": "*" } });
    const m = /^\/rest\/([A-Za-z0-9]+)(?:\.view)?$/.exec(url.pathname);
    if (!m) return new Response("Avi Music server", { headers: { "content-type": "text/plain" } });
    const ep = m[1];
    const p = url.searchParams;
    try {
      switch (ep) {
        case "ping": return reply({});
        case "getLicense": return reply({ license: { valid: true } });
        case "getOpenSubsonicExtensions": return reply({ openSubsonicExtensions: [] });
        case "getMusicFolders": return reply({ musicFolders: { musicFolder: [{ id: 1, name: "YouTube" }] } });
        case "search3": case "search2": {
          const q = (p.get("query") || "").trim();
          if (!q) return reply({ searchResult3: {} });
          const songs = await searchSongs(q, +(p.get("songCount") || 20), +(p.get("songOffset") || 0));
          return reply({ searchResult3: { song: songs } });
        }
        case "getSong": {
          const id = p.get("id") || "";
          return reply({ song: await getSong(id) });
        }
        case "stream": case "download": {
          const id = p.get("id") || "";
          if (!/^[\w-]{6,20}$/.test(id)) return fail(70, "Song not found");
          return Response.redirect(AUDIO + id, 302);
        }
        case "getCoverArt": {
          const id = p.get("id") || "";
          let target;
          if (id.startsWith("c_")) {
            target = unb64u(id.slice(2));
            const size = +(p.get("size") || 0);
            if (size && /=w\d+-h\d+/.test(target)) target = target.replace(/=w\d+-h\d+/, `=w${Math.min(size, 1200)}-h${Math.min(size, 1200)}`);
          } else if (/^[\w-]{6,20}$/.test(id)) target = `https://i.ytimg.com/vi/${id}/hqdefault.jpg`;
          if (!target || !/^https:\/\/(yt3\.googleusercontent\.com|lh3\.googleusercontent\.com|i\.ytimg\.com)\//.test(target)) return new Response("not found", { status: 404 });
          return Response.redirect(target, 302);
        }
        case "getArtists": case "getIndexes": return reply({ artists: { ignoredArticles: "", index: [] } });
        case "getAlbumList2": case "getAlbumList": return reply({ albumList2: { album: [] } });
        case "getPlaylists": return reply({ playlists: { playlist: [] } });
        case "getStarred2": case "getStarred": return reply({ starred2: {} });
        case "getGenres": return reply({ genres: { genre: [] } });
        case "getRandomSongs": return reply({ randomSongs: { song: [] } });
        case "getSongsByGenre": return reply({ songsByGenre: { song: [] } });
        case "getSimilarSongs2": case "getSimilarSongs": return reply({ similarSongs2: { song: [] } });
        case "getTopSongs": return reply({ topSongs: { song: [] } });
        case "getLyrics": return reply({ lyrics: {} });
        case "getLyricsBySongId": return reply({ lyricsList: { structuredLyrics: [] } });
        case "getInternetRadioStations": return reply({ internetRadioStations: {} });
        case "getPlayQueue": return reply({ playQueue: {} });
        case "getScanStatus": case "startScan": return reply({ scanStatus: { scanning: false, count: 0 } });
        case "getNowPlaying": return reply({ nowPlaying: {} });
        case "scrobble": case "star": case "unstar": case "setRating": case "savePlayQueue": return reply({});
        default: return fail(70, "Not supported yet: " + ep);
      }
    } catch (e) {
      return fail(0, "Upstream error: " + (e && e.message ? e.message : e));
    }
  },
};
