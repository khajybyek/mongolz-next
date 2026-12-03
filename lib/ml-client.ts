/**
 * Python ML service client — Modal/Railway/Render-д deploy хийсэн FastAPI.
 *
 * Endpoint-ууд (ml-service/main.py):
 *   POST /embed     — image bytes → 512-dim ArcFace embedding
 *   POST /detect    — image bytes → faces[] (bbox, embedding бүгд)
 *   POST /search    — image bytes → suspects/faces матч
 *   POST /reveal    — recording_id, suspect_id → reveal job
 *   GET  /stream/:camera_id  — HLS playlist
 *   POST /camera/start  — RTSP уншиж эхлэх
 *   POST /camera/stop   — RTSP зогсоох
 *   GET  /evidence/:id/level-view — case evidence rendered for a privacy level (P0–P3)
 */

const ML_URL = process.env.NEXT_PUBLIC_ML_SERVICE_URL ?? "http://localhost:8000";
const ML_TOKEN = process.env.ML_SERVICE_TOKEN ?? "";

class MLError extends Error {
  constructor(message: string, public status?: number) {
    super(message);
    this.name = "MLError";
  }
}

async function mlFetch(path: string, init: RequestInit = {}): Promise<Response> {
  const headers = new Headers(init.headers);
  if (ML_TOKEN) headers.set("Authorization", `Bearer ${ML_TOKEN}`);

  const timeout = AbortSignal.timeout(15_000);
  const signal = init.signal ? AbortSignal.any([init.signal, timeout]) : timeout;
  const res = await fetch(`${ML_URL}${path}`, { ...init, headers, signal, cache: "no-store" });

  if (!res.ok) {
    const text = await res.text().catch(() => "");
    throw new MLError(`ML ${path}: ${res.status} ${text.slice(0, 200)}`, res.status);
  }
  return res;
}

/** Зураг → 512-dim embedding */
export async function mlEmbed(image: Buffer | Blob): Promise<number[]> {
  const form = new FormData();
  const blob = image instanceof Blob ? image : new Blob([image as BlobPart]);
  form.append("file", blob, "image.jpg");

  const res = await mlFetch("/embed", { method: "POST", body: form });
  const data = (await res.json()) as { embedding: number[] };

  if (!Array.isArray(data.embedding) || data.embedding.length !== 512) {
    throw new MLError("Invalid embedding response");
  }
  return data.embedding;
}

/** Зураг доторх бүх нүүр илрүүлэх */
export interface DetectedFace {
  bbox: [number, number, number, number];
  confidence: number;
  embedding: number[];
}
export async function mlDetect(image: Buffer | Blob): Promise<DetectedFace[]> {
  const form = new FormData();
  const blob = image instanceof Blob ? image : new Blob([image as BlobPart]);
  form.append("file", blob, "image.jpg");

  const res = await mlFetch("/detect", { method: "POST", body: form });
  const data = (await res.json()) as { faces: DetectedFace[] };
  return data.faces ?? [];
}

/** Камер RTSP-г унших ажил эхлүүлэх */
export async function mlStartCamera(cameraId: string, rtspUrl: string, cameraName?: string | null): Promise<void> {
  await mlFetch("/camera/start", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      camera_id: cameraId,
      url: rtspUrl,
      ...(cameraName ? { camera_name: cameraName } : {}),
    }),
  });
}

export async function mlStopCamera(cameraId: string): Promise<void> {
  await mlFetch("/camera/stop", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ camera_id: cameraId }),
  });
}

export async function mlHoldCameraPrivacy(cameraId: string): Promise<void> {
  await mlFetch("/camera/privacy/hold", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ camera_id: cameraId }),
  });
}

export async function mlRefreshCameraPrivacy(cameraId: string): Promise<{
  privacy_mode: string; privacy_source: string; consent_confirmed: boolean;
}> {
  const res = await mlFetch("/camera/privacy/refresh", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ camera_id: cameraId }),
  });
  return (await res.json()) as { privacy_mode: string; privacy_source: string; consent_confirmed: boolean };
}

export interface ActiveCamera {
  camera_id: string;
  camera_name: string | null;
  started_at: string | null;
  fps: number | null;
  /** Supervisor restarts since the session was first started (ML ≥ 2026-09-07). */
  restart_count?: number | null;
  last_error?: string | null;
  /**
   * "running" = capturing (HLS playable); "backoff" = the source dropped and
   * the supervisor is waiting to retry (ML ≥ 2026-09-27; older builds omit it
   * and only ever report running cameras).
   */
  state?: "running" | "backoff" | null;
  /** When the supervisor will next try to reconnect (ISO UTC), backoff only. */
  next_retry_at?: string | null;
  /**
   * Capture-time privacy mode from the camera's schedule (ML ≥ 2026-09-28).
   * "private" = face recognition, face rows, alerts and edge inference are
   * off and the footage cannot be revealed; masking is on in both modes.
   * null / absent = not evaluated yet, or an older ML build.
   */
  privacy_mode?: "standard" | "private" | null;
  /**
   * Why: "schedule" (evaluated from the camera's schedule), "consent"
   * (consent requirement blocks identification), "none" (no
   * schedule applies) or "fail_closed" (the ML service could not read the
   * schedule, so recognition is paused whatever the schedule says).
   */
  privacy_source?: "schedule" | "consent" | "none" | "fail_closed" | null;
}

/** Everything the ML supervisor knows: streaming cameras and cameras in backoff. */
export interface CameraSupervisionStatus {
  /** Running captures — HLS playable. */
  active: ActiveCamera[];
  /** Supervised cameras whose capture dropped and that wait for a retry. */
  reconnecting: ActiveCamera[];
}

/**
 * `GET /camera/active` in full. Resolves to `null` when the service is
 * unreachable so callers can distinguish "nothing streaming" from "ML down".
 * An ML build without the `reconnecting` list yields an empty one.
 */
export async function mlCameraSupervision(): Promise<CameraSupervisionStatus | null> {
  try {
    const res = await mlFetch("/camera/active");
    const data = (await res.json()) as { cameras?: ActiveCamera[]; reconnecting?: ActiveCamera[] };
    return {
      active: Array.isArray(data.cameras) ? data.cameras : [],
      reconnecting: Array.isArray(data.reconnecting)
        ? data.reconnecting.map((c) => ({ ...c, state: "backoff" as const }))
        : [],
    };
  } catch {
    return null;
  }
}

/**
 * Cameras the ML service is currently capturing (HLS playable). Resolves to
 * `null` when the service is unreachable so callers can distinguish "nothing
 * streaming" from "ML down".
 */
export async function mlActiveCameras(): Promise<ActiveCamera[] | null> {
  const status = await mlCameraSupervision();
  return status ? status.active : null;
}

/**
 * Quick reachability probe — admin-аас камер нэмэх/засах үед URL хүрэх
 * эсэхийг шалгахад. ML side timeout ~8s. Үргэлж resolved JSON буцаана
 * (200-аас өөр статусыг ML side-ээс гаргадаггүй, no-throw гэрээгээр UI
 * нь { ok: false, error } гэдэг payload-оор алдааг харуулна).
 */
export interface CameraTestResult {
  ok: boolean;
  error?: string;
  info?: { width: number; height: number; fps: number };
}

export async function mlTestCamera(
  url: string,
  camType: string,
): Promise<CameraTestResult> {
  try {
    const res = await mlFetch("/camera/test", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url, cam_type: camType }),
    });
    return (await res.json()) as CameraTestResult;
  } catch (e) {
    const msg = e instanceof MLError ? `ML ${e.status ?? ""}`.trim() : "ML холбогдсонгүй";
    return { ok: false, error: msg };
  }
}

/** Reveal job-ийг ML service-руу trigger хийнэ. job_id өмнө нь DB-д үүссэн байна. */
export async function mlTriggerReveal(jobId: string): Promise<void> {
  await mlFetch("/reveal/run", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ job_id: jobId }),
  });
}

export interface LevelViewOptions {
  /** Browser byte-range request, forwarded so the player can seek / probe. */
  range?: string | null;
  ifRange?: string | null;
  /** The incoming request's signal: a closed tab stops the upstream render. */
  signal?: AbortSignal;
}

/**
 * Time to wait for the ML service to START answering a level view. A cold
 * render (decrypt → restore the faces this level may see → mask the rest →
 * re-encode) takes seconds to tens of seconds; once the headers arrive the
 * timer is cleared, so a long clip still streams to the end.
 */
const LEVEL_VIEW_HEADERS_TIMEOUT_MS = 55_000;

/**
 * `GET /evidence/{evidence_id}/level-view?level=&viewer=` — a case's evidence
 * clip rendered for one privacy level (P0 masks every face … P3 restores every
 * face). `evidenceId` is incident_recordings.id. The CALLER must have computed
 * `level` from the viewer's own profile and membership (lib/privacy-levels);
 * this helper only refuses a value outside 0..3.
 *
 * Resolves with the raw upstream response for 2xx and 416 (the route passes
 * both through, like /api/recordings/[id]/view); throws MLError otherwise.
 */
export async function mlLevelView(
  evidenceId: string,
  level: number,
  viewer: string,
  opts: LevelViewOptions = {},
): Promise<Response> {
  if (!Number.isInteger(level) || level < 0 || level > 3) {
    throw new MLError("ML level-view: invalid privacy level");
  }
  const headers = new Headers();
  if (ML_TOKEN) headers.set("Authorization", `Bearer ${ML_TOKEN}`);
  if (opts.range) {
    headers.set("Range", opts.range);
    if (opts.ifRange) headers.set("If-Range", opts.ifRange);
  }

  const timeout = new AbortController();
  const timer = setTimeout(() => timeout.abort(new Error("ML level-view: timeout")), LEVEL_VIEW_HEADERS_TIMEOUT_MS);
  const signal = opts.signal ? AbortSignal.any([opts.signal, timeout.signal]) : timeout.signal;
  const params = new URLSearchParams({ level: String(level), viewer });

  let res: Response;
  try {
    res = await fetch(
      `${ML_URL}/evidence/${encodeURIComponent(evidenceId)}/level-view?${params}`,
      { headers, signal, cache: "no-store" },
    );
  } catch (e) {
    throw new MLError(`ML level-view: unreachable (${e instanceof Error ? e.name : "error"})`);
  } finally {
    clearTimeout(timer);
  }

  if (res.ok || res.status === 416) return res;
  const text = await res.text().catch(() => "");
  throw new MLError(`ML level-view: ${res.status} ${text.slice(0, 200)}`, res.status);
}

export function isMlAvailable(): boolean {
  return Boolean(ML_URL);
}

/** HLS playlist URL — <video> tag-д шууд тавьж болно */
export function mlStreamUrl(cameraId: string): string {
  return `/api/ml/stream/${encodeURIComponent(cameraId)}/index.m3u8`;
}

export { MLError };
