import type {
  BrowsePage,
  BrowseQuery,
  CatalogCard,
  EpisodeItem,
  EpisodePage,
  EpisodeResolve,
  FeedSection,
  HomeFeed,
  LineOption,
  ResolvedStream,
  Suggestion,
  WorkDetail,
} from "../../types/mydouyin-plugin";

const USER_AGENT = "MyDouyin-Radio/0.1.1";
const MIRROR_KV_KEY = "radio_working_mirror";
const DEFAULT_MIRRORS = [
  "https://de1.api.radio-browser.info",
  "https://fi1.api.radio-browser.info",
  "https://all.api.radio-browser.info",
  "https://at1.api.radio-browser.info",
  "https://nl1.api.radio-browser.info",
];

const API_TIMEOUT_MS = 8000;
const PLAYLIST_TIMEOUT_MS = 4000;
const CLICK_PING_TIMEOUT_MS = 1500;
const MAX_STATION_CACHE = 500;

interface RadioStation {
  stationuuid: string;
  name: string;
  url: string;
  url_resolved: string;
  homepage?: string;
  favicon?: string;
  tags?: string;
  country?: string;
  countrycode?: string;
  state?: string;
  language?: string;
  languagecodes?: string;
  votes?: number;
  codec?: string;
  bitrate?: number;
  hls?: number;
  lastcheckok?: number;
  clickcount?: number;
  clicktrend?: number;
}

const COUNTRY_LABELS: Record<string, string> = {
  CN: "中国大陆",
  HK: "中国香港",
  TW: "中国台湾",
  MO: "中国澳门",
  SG: "新加坡",
  MY: "马来西亚",
  US: "美国",
  GB: "英国",
  JP: "日本",
  KR: "韩国",
  DE: "德国",
  FR: "法国",
  CA: "加拿大",
  AU: "澳大利亚",
  RU: "俄罗斯",
  ES: "西班牙",
  IT: "意大利",
  NL: "荷兰",
  CH: "瑞士",
  SE: "瑞典",
  BR: "巴西",
  IN: "印度",
};

const POPULAR_SUGGESTIONS: Suggestion[] = [
  { label: "中国之声", subtitle: "华语新闻广播" },
  { label: "BBC World Service", subtitle: "英国国际新闻" },
  { label: "Radio Paradise", subtitle: "320k 无广告精选音乐" },
  { label: "NHK", subtitle: "日本公共广播" },
  { label: "Jazz", subtitle: "爵士音乐电台" },
  { label: "Classical", subtitle: "古典交响乐" },
  { label: "Lo-Fi", subtitle: "专注学习轻音乐" },
  { label: "France Info", subtitle: "法国新闻电台" },
];

interface CuratedStation {
  keys: string[];
  urls: string[];
  favicon?: string;
}

// Verified multi-line stream URLs and official logos for flagship Chinese stations
// whose Radio Browser entries frequently contain broken TLS or retired hosts.
const CURATED_STATIONS: CuratedStation[] = [
  {
    keys: ["cnr-1中国之声", "cnr1中国之声", "中国之声", "中央人民广播电台中国之声"],
    urls: [
      "https://ngcdn001.cnr.cn/live/zgzs/index.m3u8",
      "http://ngcdn002.cnr.cn/live/zgzs/index.m3u8",
      "http://lhttp.qtfm.cn/live/15318317/64k.mp3",
    ],
    favicon: "https://cnvod.cnr.cn/audio2017/ondemand/media/1100/20210425/1619317448858.jpg",
  },
  {
    keys: ["cnr-2经济之声", "cnr2经济之声", "经济之声"],
    urls: ["https://ngcdn002.cnr.cn/live/jjzs/index.m3u8"],
  },
  {
    keys: ["cnr-3音乐之声", "cnr3音乐之声", "音乐之声", "musicradio音乐之声"],
    urls: ["https://ngcdn001.cnr.cn/live/yyzs/index.m3u8"],
    favicon: "https://cnvod.cnr.cn/audio2017/ondemand/img/1100/20191224/1577155745280.png",
  },
  {
    keys: ["cctv-13新闻(伴音)", "cctv-13新闻伴音", "cctv13新闻(伴音)", "cctv13新闻伴音", "cctv-13新闻"],
    urls: ["https://piccpndali.v.myalicdn.com/audio/cctv13_2.m3u8"],
  },
  {
    keys: ["cctv-4中文国际伴音", "cctv-4中文国际(伴音)", "cctv4中文国际伴音", "cctv-4中文国际"],
    urls: ["https://piccpndali.v.myalicdn.com/audio/cctv4_2.m3u8"],
  },
  {
    keys: ["cctv-1综合伴音", "cctv-1综合(伴音)", "cctv1综合伴音"],
    urls: ["https://piccpndali.v.myalicdn.com/audio/cctv1_2.m3u8"],
  },
  {
    keys: ["环球资讯", "环球资讯广播", "crinewsradio"],
    urls: ["http://sk.cri.cn/905.m3u8"],
    favicon: "https://ytweb.radio.cn/favicon.ico",
  },
  {
    keys: ["cri中文环球广播·crichineseservice", "cri中文环球广播", "中文环球广播"],
    urls: ["http://sk.cri.cn/hyhq.m3u8"],
    favicon: "https://ytweb.radio.cn/favicon.ico",
  },
  {
    keys: ["第一财经", "第一财经广播"],
    urls: ["http://lhttp.qtfm.cn/live/276/64k.mp3"],
  },
  {
    keys: ["国际新闻"],
    urls: ["http://lhttp.qtfm.cn/live/20500172/64k.mp3"],
    favicon: "https://pic.qtfm.cn/sso/48/1678171152584_a6BwhQSVz.png",
  },
  {
    keys: ["清晨音乐台"],
    urls: ["http://lhttp.qtfm.cn/live/4915/64k.mp3"],
    favicon: "https://pic.qtfm.cn/2022/0211/20220211102019.jpeg",
  },
  {
    keys: ["怀集音乐之声"],
    urls: ["http://lhttp.qtfm.cn/live/4804/64k.mp3"],
  },
  {
    keys: ["rthkradio1", "rthkradio-1", "香港电台第一台", "香港電台第一台"],
    urls: [
      "https://rthkradio1-live.akamaized.net/hls/live/2035313/radio1/master.m3u8",
      "http://stm.rthk.hk/radio1",
    ],
  },
  {
    keys: ["rthkradio2", "rthkradio-2", "香港电台第二台", "香港電台第二台"],
    urls: [
      "https://rthkradio2-live.akamaized.net/hls/live/2040078/radio2/master.m3u8",
      "http://stm.rthk.hk/radio2",
    ],
  },
  {
    keys: ["asiafm亚洲音乐台(新)", "asiafm亚洲音乐台"],
    urls: ["https://live.xmcdn.com/live/764/64.m3u8"],
  },
  {
    keys: ["891线上音乐台高清", "891线上音乐台"],
    urls: ["https://live.fm891.net/192k.aac"],
    favicon: "https://pic.qtfm.cn/2025/1001/20251001070637.png",
  },
  {
    keys: ["中广新闻网", "中廣新聞網"],
    urls: ["https://n03.rcs.revma.com/78fm9wyy2tzuv"],
    favicon: "https://www.bcc.com.tw/images/lg1.jpg",
  },
  {
    keys: ["中广流行网", "中廣流行網"],
    urls: ["https://n03.rcs.revma.com/aw9uqyxy2tzuv"],
    favicon: "https://www.bcc.com.tw/images/lg2.jpg",
  },
  {
    keys: ["怀旧音乐广播"],
    urls: ["https://live.ximalaya.com/radio-first-page-app/live/2629/64.m3u8"],
  },
  {
    keys: ["天籁之音-经典正流行", "天籁之音"],
    urls: ["http://play-radio-stream3.hndt.com/now/WUBA5hW2/chunklist.m3u8"],
  },
];

const stationCache = new Map<string, RadioStation>();
const stationExtraURLsByUUID = new Map<string, string[]>();
const stationExtraURLsByName = new Map<string, string[]>();

function isUsingDefaultMirrors(): boolean {
  const cfgBase = (host.config().baseUrl || "").trim().replace(/\/+$/, "");
  return !cfgBase || isDefaultMirror(cfgBase);
}

function normalizeStationName(name?: string): string {
  return (name || "")
    .trim()
    .toLowerCase()
    .replace(/[（）]/g, (ch) => (ch === "（" ? "(" : ")"))
    .replace(/[－—–]/g, "-")
    .replace(/\s+/g, "");
}

function findCuratedStation(name?: string): CuratedStation | undefined {
  if (!isUsingDefaultMirrors()) return undefined;
  const key = normalizeStationName(name);
  if (!key) return undefined;
  return CURATED_STATIONS.find((entry) => entry.keys.includes(key));
}

function rememberExtraURLs(uuid: string, name: string, urls: string[]): void {
  if (urls.length === 0) return;
  const mergeInto = (store: Map<string, string[]>, key: string) => {
    if (!key) return;
    if (store.size >= MAX_STATION_CACHE && !store.has(key)) {
      const firstKey = store.keys().next().value;
      if (firstKey !== undefined) {
        store.delete(firstKey);
      }
    }
    const prev = store.get(key) || [];
    const seen = new Set(prev.map((u) => u.toLowerCase()));
    const next = prev.slice();
    for (const u of urls) {
      const k = u.toLowerCase();
      if (!seen.has(k)) {
        seen.add(k);
        next.push(u);
      }
    }
    store.set(key, next.slice(0, 8));
  };
  mergeInto(stationExtraURLsByUUID, uuid.trim());
  mergeInto(stationExtraURLsByName, normalizeStationName(name));
}

function getRememberedExtraURLs(uuid: string, name: string): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  const add = (list?: string[]) => {
    if (!list) return;
    for (const u of list) {
      const k = u.toLowerCase();
      if (!seen.has(k)) {
        seen.add(k);
        out.push(u);
      }
    }
  };
  add(stationExtraURLsByUUID.get(uuid.trim()));
  add(stationExtraURLsByName.get(normalizeStationName(name)));
  return out;
}

function cacheStation(st: RadioStation): void {
  const id = (st.stationuuid || "").trim();
  if (!id) return;
  if (stationCache.size >= MAX_STATION_CACHE && !stationCache.has(id)) {
    const firstKey = stationCache.keys().next().value;
    if (firstKey !== undefined) {
      stationCache.delete(firstKey);
    }
  }
  stationCache.set(id, st);
}

function cleanURL(raw?: string): string {
  const s = (raw || "").trim();
  if (!s) return "";
  const lower = s.toLowerCase();
  if (lower.startsWith("http://") || lower.startsWith("https://")) {
    return s.replace(/ /g, "%20");
  }
  return "";
}

// Repair broken/migrated Qingting FM stream URLs commonly indexed by Radio Browser:
// - https://lhttp.qtfm.cn drops TLS on port 443; http://lhttp.qtfm.cn works in ~50ms.
// - lhttp.qingting.fm was migrated to http://lhttp.qtfm.cn.
function repairStreamURLs(raw?: string): { primary: string[]; fallback: string[] } {
  const cleaned = cleanURL(raw);
  if (!cleaned) return { primary: [], fallback: [] };
  try {
    const u = new URL(cleaned);
    const hostLower = u.hostname.toLowerCase();
    if (hostLower === "lhttp.qtfm.cn") {
      if (u.protocol === "https:") {
        u.protocol = "http:";
        return { primary: [u.toString()], fallback: [] };
      }
      return { primary: [cleaned], fallback: [] };
    }
    if (hostLower === "lhttp.qingting.fm") {
      const migrated = new URL(cleaned);
      migrated.protocol = "http:";
      migrated.hostname = "lhttp.qtfm.cn";
      return { primary: [migrated.toString()], fallback: [cleaned] };
    }
  } catch {
    // Fall through to returning cleaned URL verbatim.
  }
  return { primary: [cleaned], fallback: [] };
}

function faviconScore(raw?: string): number {
  const u = cleanURL(raw);
  if (!u) return 0;
  let score = u.toLowerCase().startsWith("https://") ? 2 : 1;
  const pathPart = u.toLowerCase().split("?")[0].split("#")[0];
  if (pathPart.endsWith(".svg")) {
    return score; // Go image.Decode cannot decode SVG; prefer raster images.
  }
  if (pathPart.endsWith(".ico")) {
    return score + 4;
  }
  if (
    pathPart.endsWith(".png") ||
    pathPart.endsWith(".jpg") ||
    pathPart.endsWith(".jpeg") ||
    pathPart.endsWith(".webp")
  ) {
    return score + 8;
  }
  return score + 6;
}

function pickBestFavicon(a?: string, b?: string): string {
  const ca = cleanURL(a);
  const cb = cleanURL(b);
  return faviconScore(cb) > faviconScore(ca) ? cb : ca;
}

function isDefaultMirror(base: string): boolean {
  const norm = base.replace(/\/+$/, "").toLowerCase();
  return DEFAULT_MIRRORS.some((m) => m.toLowerCase() === norm);
}

function mirrorCandidates(): string[] {
  const cfgBase = (host.config().baseUrl || "").trim().replace(/\/+$/, "");
  if (cfgBase && !isDefaultMirror(cfgBase)) {
    return [cfgBase];
  }
  const out: string[] = [];
  const push = (u: string) => {
    const norm = u.trim().replace(/\/+$/, "");
    if (norm && !out.includes(norm)) {
      out.push(norm);
    }
  };
  const cached = (host.kvGet(MIRROR_KV_KEY) || "").trim();
  if (cached && isDefaultMirror(cached)) {
    push(cached);
  }
  if (cfgBase) {
    push(cfgBase);
  }
  for (const m of DEFAULT_MIRRORS) {
    push(m);
  }
  return out;
}

async function fetchWithTimeout(
  url: string,
  init: RequestInit,
  timeoutMs: number
): Promise<Response> {
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), timeoutMs);
  try {
    return await fetch(url, { ...init, signal: ac.signal });
  } finally {
    clearTimeout(timer);
  }
}

async function apiGetJSON<T>(
  path: string,
  params?: Record<string, string | number | boolean | undefined>
): Promise<{ data: T; mirror: string }> {
  const qs = new URLSearchParams();
  if (params) {
    for (const [k, v] of Object.entries(params)) {
      if (v === undefined || v === "") continue;
      qs.set(k, String(v));
    }
  }
  const suffix = qs.toString() ? `${path}?${qs.toString()}` : path;
  const mirrors = mirrorCandidates();
  let lastErr: Error | null = null;

  for (const mirror of mirrors) {
    const fullURL = `${mirror}${suffix}`;
    try {
      const resp = await fetchWithTimeout(
        fullURL,
        {
          method: "GET",
          headers: {
            "User-Agent": USER_AGENT,
            Accept: "application/json",
          },
        },
        API_TIMEOUT_MS
      );
      if (resp.status === 429 || resp.status >= 500) {
        lastErr = new Error(`radio-browser HTTP ${resp.status} from ${mirror}`);
        continue;
      }
      if (!resp.ok) {
        throw new Error(`radio-browser HTTP ${resp.status} for ${path}`);
      }
      const data = (await resp.json()) as T;
      if (isDefaultMirror(mirror)) {
        host.kvSet(MIRROR_KV_KEY, mirror);
      }
      return { data, mirror };
    } catch (err) {
      lastErr = err instanceof Error ? err : new Error(String(err));
    }
  }
  throw lastErr || new Error("radio-browser API unavailable");
}

function normalizeCodec(raw?: string): string {
  const c = (raw || "").trim().toUpperCase();
  if (!c || c === "UNKNOWN") return "";
  return c;
}

function isHLSStream(rawURL: string, st?: RadioStation): boolean {
  try {
    const u = new URL(rawURL);
    const p = u.pathname.toLowerCase();
    if (p.endsWith(".m3u8") || p.includes(".m3u8/")) return true;
    if (u.search.toLowerCase().includes(".m3u8")) return true;
    if (
      p.endsWith(".mp3") ||
      p.endsWith(".aac") ||
      p.endsWith(".m4a") ||
      p.endsWith(".ogg") ||
      p.endsWith(".flac")
    ) {
      return false;
    }
  } catch {
    const lower = rawURL.toLowerCase();
    if (lower.includes(".m3u8")) return true;
  }
  if (st && st.hls === 1) return true;
  const codec = normalizeCodec(st?.codec);
  if (codec === "HLS") return true;
  return false;
}

function isPlaylistWrapper(rawURL: string): boolean {
  try {
    const p = new URL(rawURL).pathname.toLowerCase();
    return p.endsWith(".pls") || p.endsWith(".m3u");
  } catch {
    const lower = rawURL.toLowerCase().split("?")[0];
    return lower.endsWith(".pls") || lower.endsWith(".m3u");
  }
}

function parsePlaylistText(body: string): string[] {
  const urls: string[] = [];
  const seen = new Set<string>();
  const add = (candidate: string) => {
    const c = cleanURL(candidate);
    if (c && !seen.has(c)) {
      seen.add(c);
      urls.push(c);
    }
  };
  for (const rawLine of body.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#") || line.startsWith(";")) continue;
    const plsMatch = /^file\d+\s*=\s*(.+)$/i.exec(line);
    if (plsMatch) {
      add(plsMatch[1]);
      continue;
    }
    if (/^https?:\/\//i.test(line)) {
      add(line);
    }
  }
  return urls;
}

async function expandStreamURL(rawURL: string): Promise<string[]> {
  const cleaned = cleanURL(rawURL);
  if (!cleaned) return [];
  if (!isPlaylistWrapper(cleaned)) {
    return [cleaned];
  }
  try {
    const resp = await fetchWithTimeout(
      cleaned,
      {
        method: "GET",
        headers: { "User-Agent": USER_AGENT },
      },
      PLAYLIST_TIMEOUT_MS
    );
    if (!resp.ok) {
      return [cleaned];
    }
    const text = await resp.text();
    const extracted = parsePlaylistText(text);
    return extracted.length > 0 ? extracted : [cleaned];
  } catch {
    return [cleaned];
  }
}

function countryLabel(st: RadioStation): string {
  const cc = (st.countrycode || "").trim().toUpperCase();
  if (cc && COUNTRY_LABELS[cc]) {
    return COUNTRY_LABELS[cc];
  }
  return (st.country || "").trim();
}

function splitTags(raw?: string): string[] {
  if (!raw) return [];
  const out: string[] = [];
  const seen = new Set<string>();
  for (const part of raw.split(",")) {
    const t = part.trim();
    if (!t || t.length > 28) continue;
    const key = t.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(t);
    if (out.length >= 6) break;
  }
  return out;
}

function stationQualityBadge(st: RadioStation): string {
  const codec = normalizeCodec(st.codec);
  const br = Number(st.bitrate || 0);
  const hls = st.hls === 1;
  const parts: string[] = [];
  if (hls) {
    parts.push("HLS");
  } else if (codec) {
    parts.push(codec);
  }
  if (br > 0) {
    parts.push(`${br}k`);
  }
  if (parts.length === 0) {
    return "直播";
  }
  return parts.join(" · ");
}

function stationStreamURL(st: RadioStation): string {
  const r = repairStreamURLs(st.url_resolved);
  if (r.primary.length > 0) return r.primary[0];
  const f = repairStreamURLs(st.url);
  if (f.primary.length > 0) return f.primary[0];
  return cleanURL(st.url_resolved) || cleanURL(st.url);
}

function filterValidStations(list: RadioStation[]): RadioStation[] {
  if (!Array.isArray(list)) return [];
  const out: RadioStation[] = [];
  const byNormName = new Map<string, RadioStation>();
  const seenUUID = new Set<string>();
  const seenURL = new Set<string>();

  for (const raw of list) {
    if (!raw || typeof raw !== "object") continue;
    const uuid = (raw.stationuuid || "").trim();
    const name = (raw.name || "").trim();
    const stream = stationStreamURL(raw);
    if (!uuid || !name || !stream) continue;
    if (seenUUID.has(uuid)) continue;
    seenUUID.add(uuid);

    const curated = findCuratedStation(name);
    const repairedResolved = repairStreamURLs(raw.url_resolved);
    const repairedFallback = repairStreamURLs(raw.url);
    const candidateURLs = [
      ...repairedResolved.primary,
      ...repairedFallback.primary,
      ...repairedResolved.fallback,
      ...repairedFallback.fallback,
    ];

    const normName = normalizeStationName(name);
    const existing = normName ? byNormName.get(normName) : undefined;
    if (existing) {
      rememberExtraURLs(existing.stationuuid, existing.name, candidateURLs);
      existing.favicon = pickBestFavicon(existing.favicon, raw.favicon);
      if (curated?.favicon) {
        existing.favicon = pickBestFavicon(existing.favicon, curated.favicon);
      }
      if ((raw.bitrate || 0) > (existing.bitrate || 0)) {
        existing.bitrate = raw.bitrate;
      }
      if ((raw.votes || 0) > (existing.votes || 0)) {
        existing.votes = raw.votes;
      }
      if ((raw.clickcount || 0) > (existing.clickcount || 0)) {
        existing.clickcount = raw.clickcount;
      }
      cacheStation(existing);
      continue;
    }

    const urlKey = stream.toLowerCase();
    if (seenURL.has(urlKey)) continue;
    seenURL.add(urlKey);

    const st: RadioStation = {
      ...raw,
      favicon: curated?.favicon ? pickBestFavicon(raw.favicon, curated.favicon) : cleanURL(raw.favicon),
    };
    if (normName) {
      byNormName.set(normName, st);
    }
    if (candidateURLs.length > 1) {
      rememberExtraURLs(uuid, name, candidateURLs);
    }
    cacheStation(st);
    out.push(st);
  }
  return out;
}

function stationToCard(st: RadioStation): CatalogCard {
  const uuid = (st.stationuuid || "").trim();
  const title = (st.name || "").trim() || uuid;
  const area = countryLabel(st);
  const tags = splitTags(st.tags);
  const favicon = cleanURL(st.favicon);
  const lang = (st.language || "").trim();
  const votes = Number(st.votes || 0);
  const clicks = Number(st.clickcount || 0);
  const remarks = stationQualityBadge(st);

  const descParts: string[] = [];
  if (area) {
    const state = (st.state || "").trim();
    descParts.push(state ? `${area} · ${state}` : area);
  }
  if (lang) descParts.push(`语言：${lang}`);
  if (remarks) descParts.push(`音质：${remarks}`);
  if (votes > 0) descParts.push(`赞同：${votes}`);

  return {
    id: uuid,
    work_id: uuid,
    title,
    content_kind: "radio",
    area,
    language: lang,
    genres: tags.slice(0, 3),
    poster_url: favicon,
    remarks,
    description: descParts.join(" | "),
    heat_value: votes || clicks,
    playable: true,
  };
}

function buildStationDescription(st: RadioStation): string {
  const lines: string[] = [];
  const area = countryLabel(st);
  const state = (st.state || "").trim();
  if (area || state) {
    lines.push(`地区：${[area, state].filter(Boolean).join(" / ")}`);
  }
  const lang = (st.language || "").trim();
  if (lang) {
    lines.push(`语言：${lang}`);
  }
  const codec = normalizeCodec(st.codec);
  const br = Number(st.bitrate || 0);
  const fmtParts: string[] = [];
  if (st.hls === 1) fmtParts.push("HLS");
  if (codec && codec !== "HLS") fmtParts.push(codec);
  if (br > 0) fmtParts.push(`${br} kbps`);
  if (fmtParts.length > 0) {
    lines.push(`流格式：${fmtParts.join(" · ")}`);
  }
  const tags = splitTags(st.tags);
  if (tags.length > 0) {
    lines.push(`标签：${tags.join(" / ")}`);
  }
  const stats: string[] = [];
  if ((st.votes || 0) > 0) stats.push(`热门投票 ${st.votes}`);
  if ((st.clickcount || 0) > 0) stats.push(`近期收听 ${st.clickcount}`);
  if (stats.length > 0) {
    lines.push(`热度：${stats.join(" · ")}`);
  }
  const home = cleanURL(st.homepage);
  if (home) {
    lines.push(`官网：${home}`);
  }
  return lines.join("\n");
}

function mapSortOrder(rawSort?: string, fallbackOrder = "votes"): string {
  const s = (rawSort || "").trim().toLowerCase();
  switch (s) {
    case "clickcount":
      return "clickcount";
    case "clicktrend":
      return "clicktrend";
    case "bitrate":
      return "bitrate";
    case "votes":
      return "votes";
    case "trending":
    case "heat_desc":
    case "":
      return fallbackOrder;
    default:
      return fallbackOrder;
  }
}

function isCountryCode(val: string): boolean {
  return /^[A-Za-z]{2}$/.test(val.trim());
}

async function fetchStationsSearch(
  params: Record<string, string | number | boolean | undefined>
): Promise<RadioStation[]> {
  const { data } = await apiGetJSON<RadioStation[]>("/json/stations/search", {
    hidebroken: true,
    lastcheckok: 1,
    ...params,
  });
  return filterValidStations(data);
}

async function loadStationByUUID(uuid: string): Promise<RadioStation> {
  const id = (uuid || "").trim();
  if (!id) {
    throw new Error("缺少电台 stationuuid");
  }
  const cached = stationCache.get(id);
  try {
    const { data } = await apiGetJSON<RadioStation[]>("/json/stations/byuuid", {
      uuids: id,
    });
    if (Array.isArray(data) && data.length > 0 && data[0]) {
      const fresh = { ...data[0] };
      const curated = findCuratedStation(fresh.name);
      fresh.favicon = pickBestFavicon(fresh.favicon, cached?.favicon);
      if (curated?.favicon) {
        fresh.favicon = pickBestFavicon(fresh.favicon, curated.favicon);
      }
      cacheStation(fresh);
      return fresh;
    }
  } catch (err) {
    if (cached) return cached;
    throw err;
  }
  if (cached) return cached;
  throw new Error(`未找到电台 ${id}`);
}

async function pingStationClick(uuid: string): Promise<void> {
  const id = (uuid || "").trim();
  if (!id) return;
  const mirrors = mirrorCandidates();
  if (mirrors.length === 0) return;
  try {
    await fetchWithTimeout(
      `${mirrors[0]}/json/url/${encodeURIComponent(id)}`,
      {
        method: "GET",
        headers: { "User-Agent": USER_AGENT },
      },
      CLICK_PING_TIMEOUT_MS
    );
  } catch {
    // Best-effort Radio Browser telemetry ping; never fail playback.
  }
}

function formatLineLabel(prefix: string, streamURL: string, st: RadioStation): string {
  const codec = normalizeCodec(st.codec);
  const br = Number(st.bitrate || 0);
  const hls = isHLSStream(streamURL, st);
  const detail: string[] = [];
  if (hls) {
    detail.push("HLS");
  } else if (codec) {
    detail.push(codec);
  }
  if (br > 0) {
    detail.push(`${br}kbps`);
  }
  if (detail.length === 0) {
    return prefix;
  }
  return `${prefix} · ${detail.join(" ")}`;
}

async function buildStationLines(st: RadioStation): Promise<LineOption[]> {
  const repairedPrimary = repairStreamURLs(st.url_resolved);
  const repairedFallback = repairStreamURLs(st.url);
  const rememberedExtras = getRememberedExtraURLs(st.stationuuid, st.name);
  const curated = findCuratedStation(st.name);

  const candidates: Array<{ url: string; primary: boolean }> = [];
  const seen = new Set<string>();
  const addExpanded = async (raw: string, primary: boolean) => {
    if (!raw) return;
    const expanded = await expandStreamURL(raw);
    for (const u of expanded) {
      const rep = repairStreamURLs(u);
      for (const ru of [...rep.primary, ...rep.fallback]) {
        const key = ru.toLowerCase();
        if (!seen.has(key)) {
          seen.add(key);
          candidates.push({ url: ru, primary });
        }
      }
    }
  };

  // Curated verified streams go first for known flagship Chinese stations.
  if (curated) {
    for (const cu of curated.urls) {
      await addExpanded(cu, candidates.length === 0);
    }
  }
  for (const pu of repairedPrimary.primary) {
    await addExpanded(pu, candidates.length === 0);
  }
  for (const fu of repairedFallback.primary) {
    await addExpanded(fu, candidates.length === 0);
  }
  for (const eu of rememberedExtras) {
    await addExpanded(eu, false);
  }
  // Low-priority retired/unmigrated fallbacks last.
  for (const lf of [...repairedPrimary.fallback, ...repairedFallback.fallback]) {
    await addExpanded(lf, false);
  }

  const lines: LineOption[] = [];
  const quality = stationQualityBadge(st);
  candidates.slice(0, 8).forEach((cand, idx) => {
    const hls = isHLSStream(cand.url, st);
    const urlKind = hls ? "live_hls" : "live_audio";
    const isPrimary = idx === 0;
    const provId = isPrimary ? "primary" : idx === 1 ? "fallback" : `fallback-${idx}`;
    const prefix = isPrimary ? "主线路" : idx === 1 ? "备用线路" : `备用线路 ${idx}`;
    lines.push({
      id: provId,
      provider_id: provId,
      label: formatLineLabel(prefix, cand.url, st),
      url: cand.url,
      url_kind: urlKind,
      resolve_required: false,
      preference_weight: isPrimary ? 100 : Math.max(10, 80 - idx * 10),
      quality,
    });
  });
  return lines;
}

export async function homeFeed(_cursor: string): Promise<HomeFeed> {
  const shelfDefs: Array<{
    id: string;
    title: string;
    subtitle: string;
    load: () => Promise<RadioStation[]>;
  }> = [
    {
      id: "cn_hot",
      title: "华语热门电台",
      subtitle: "中国大陆、港澳台与海外华语直播广播",
      load: () =>
        fetchStationsSearch({
          language: "chinese",
          order: "clickcount",
          reverse: true,
          limit: 32,
        }),
    },
    {
      id: "global_top",
      title: "全球高赞广播",
      subtitle: "Radio Browser 全球听众票选热门电台",
      load: async () => {
        const { data } = await apiGetJSON<RadioStation[]>("/json/stations/topvote/16", {
          hidebroken: true,
          lastcheckok: 1,
        });
        return filterValidStations(data);
      },
    },
    {
      id: "music_chill",
      title: "音乐与轻音乐",
      subtitle: "流行、古典、爵士与全天候背景音乐台",
      load: () =>
        fetchStationsSearch({
          tag: "music",
          order: "votes",
          reverse: true,
          limit: 24,
        }),
    },
    {
      id: "news_talk",
      title: "新闻与谈话",
      subtitle: "即时资讯、公共广播与财经深度节目",
      load: () =>
        fetchStationsSearch({
          tag: "news",
          order: "clickcount",
          reverse: true,
          limit: 24,
        }),
    },
    {
      id: "hifi_picks",
      title: "高码率精选",
      subtitle: "192kbps 及以上高音质无损 / AAC / MP3 电台",
      load: () =>
        fetchStationsSearch({
          bitrateMin: 192,
          order: "votes",
          reverse: true,
          limit: 24,
        }),
    },
  ];

  let firstErr: Error | null = null;
  const results = await Promise.all(
    shelfDefs.map(async (def) => {
      try {
        const stations = await def.load();
        return { def, stations };
      } catch (err) {
        if (!firstErr) {
          firstErr = err instanceof Error ? err : new Error(String(err));
        }
        return { def, stations: [] as RadioStation[] };
      }
    })
  );

  const sections: FeedSection[] = [];
  for (const { def, stations } of results) {
    if (stations.length === 0) continue;
    sections.push({
      id: def.id,
      type: "radio_shelf",
      title: def.title,
      subtitle: def.subtitle,
      cards: stations.slice(0, 12).map(stationToCard),
    });
  }

  if (sections.length === 0 && firstErr) {
    throw firstErr;
  }

  return {
    sections,
    has_more: false,
  };
}

export async function browseCatalog(q: BrowseQuery): Promise<BrowsePage> {
  const page = Math.max(1, Number(q?.page || 1));
  const limit = Math.min(50, Math.max(1, Number(q?.limit || 24)));
  const offset = (page - 1) * limit;
  const queryText = (q?.query || "").trim();

  if (queryText) {
    const rawName = await fetchStationsSearch({
      name: queryText,
      order: "clickcount",
      reverse: true,
      offset,
      limit: limit + 1,
    });
    let combined = rawName;
    if (page === 1 && rawName.length < limit) {
      try {
        const byTag = await fetchStationsSearch({
          tag: queryText.toLowerCase(),
          order: "votes",
          reverse: true,
          limit,
        });
        const seen = new Set(rawName.map((s) => s.stationuuid));
        for (const st of byTag) {
          if (!seen.has(st.stationuuid)) {
            seen.add(st.stationuuid);
            combined.push(st);
          }
        }
      } catch {
        // Keep primary name search results if tag fallback fails.
      }
    }
    const hasMore = rawName.length > limit;
    return {
      cards: combined.slice(0, limit).map(stationToCard),
      page,
      has_more: hasMore,
    };
  }

  const kind = (q?.kind || "").trim().toLowerCase();
  const filters = q?.filters || {};
  const area = (q?.area || filters.area || "").trim();
  const genre = (q?.genre || filters.genre || "").trim();
  const language = (filters.language || "").trim();
  const codec = (filters.codec || "").trim();
  const fallbackOrder = kind === "news" ? "clickcount" : "votes";
  const order = mapSortOrder(q?.sort || filters.sort, fallbackOrder);

  const params: Record<string, string | number | boolean | undefined> = {
    order,
    reverse: true,
    offset,
    limit: limit + 1,
  };

  if (kind === "cn") {
    if (isCountryCode(area)) {
      params.countrycode = area.toUpperCase();
    } else {
      params.language = "chinese";
    }
    if (genre) {
      params.tag = genre;
    }
  } else if (kind === "music") {
    params.tag = genre || "music";
    if (isCountryCode(area)) {
      params.countrycode = area.toUpperCase();
    }
  } else if (kind === "news") {
    params.tag = genre || "news";
    if (isCountryCode(area)) {
      params.countrycode = area.toUpperCase();
    } else if (area) {
      params.language = area.toLowerCase();
    }
  } else {
    if (isCountryCode(area)) {
      params.countrycode = area.toUpperCase();
    } else if (area) {
      params.language = area.toLowerCase();
    }
    if (genre) {
      params.tag = genre;
    }
  }

  if (language && !params.language) {
    params.language = language.toLowerCase();
  }
  if (codec) {
    params.codec = codec.toUpperCase();
  }

  const stations = await fetchStationsSearch(params);
  const hasMore = stations.length > limit;
  return {
    cards: stations.slice(0, limit).map(stationToCard),
    page,
    has_more: hasMore,
  };
}

export async function suggest(prefix: string): Promise<Suggestion[]> {
  const q = (prefix || "").trim();
  if (!q) {
    return POPULAR_SUGGESTIONS;
  }
  try {
    const stations = await fetchStationsSearch({
      name: q,
      order: "clickcount",
      reverse: true,
      limit: 8,
    });
    const out: Suggestion[] = stations.map((st) => {
      const subParts = [countryLabel(st), stationQualityBadge(st)].filter(Boolean);
      return {
        label: st.name.trim(),
        subtitle: subParts.join(" · "),
        variant_id: st.stationuuid,
        playable: true,
      };
    });
    if (out.length > 0) {
      return out;
    }
  } catch {
    // Fall back to filtered local suggestions if network errors while typing.
  }
  const lower = q.toLowerCase();
  return POPULAR_SUGGESTIONS.filter(
    (s) => s.label.toLowerCase().includes(lower) || (s.subtitle || "").toLowerCase().includes(lower)
  );
}

export async function detail(stationUuid: string): Promise<WorkDetail> {
  const st = await loadStationByUUID(stationUuid);
  const card = stationToCard(st);
  const desc = buildStationDescription(st);
  return {
    card,
    description: desc,
    current_episode_count: 1,
    total_episode_count: 1,
    episode_progress_text: "正在直播",
  };
}

export async function episodes(
  stationUuid: string,
  offset: number,
  _limit: number
): Promise<EpisodePage> {
  const id = (stationUuid || "").trim();
  if (!id || offset > 0) {
    return { episodes: [], offset: Math.max(0, offset || 0), limit: 1, total_count: id ? 1 : 0, has_more: false };
  }
  const item: EpisodeItem = {
    id,
    number: 1,
    title: "正在直播",
    token: id,
  };
  return {
    episodes: [item],
    offset: 0,
    limit: 1,
    total_count: 1,
    has_more: false,
  };
}

export async function allEpisodes(stationUuid: string): Promise<EpisodeItem[]> {
  const id = (stationUuid || "").trim();
  if (!id) return [];
  return [
    {
      id,
      number: 1,
      title: "正在直播",
      token: id,
    },
  ];
}

export async function resolveEpisode(episodeToken: string): Promise<EpisodeResolve> {
  const st = await loadStationByUUID(episodeToken);
  const lines = await buildStationLines(st);
  if (lines.length === 0) {
    throw new Error("该电台暂无可用直播音频流地址");
  }
  return {
    episode_id: st.stationuuid,
    episode_token: st.stationuuid,
    display_name: "正在直播",
    episode_number: 1,
    lines,
  };
}

export async function resolvePlayable(
  episodeToken: string,
  preferredProviderId: string
): Promise<ResolvedStream> {
  const st = await loadStationByUUID(episodeToken);
  const [lines] = await Promise.all([
    buildStationLines(st),
    pingStationClick(st.stationuuid),
  ]);
  if (lines.length === 0) {
    throw new Error("该电台暂无可用直播音频流地址");
  }
  const pref = (preferredProviderId || "").trim().toLowerCase();
  let chosen = lines[0];
  if (pref) {
    const matched = lines.find(
      (l) => l.provider_id.toLowerCase() === pref || l.id.toLowerCase() === pref
    );
    if (matched) {
      chosen = matched;
    }
  }
  return {
    stream_url: chosen.url,
    url_kind: chosen.url_kind,
    is_live: true,
    provider_id: chosen.provider_id,
    label: chosen.label,
    headers: {
      "User-Agent": USER_AGENT,
    },
    episode_id: st.stationuuid,
    episode_token: st.stationuuid,
    display_name: "正在直播",
    lines,
  };
}
