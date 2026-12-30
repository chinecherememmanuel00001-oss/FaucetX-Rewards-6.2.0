import { useEffect, useRef, useState } from 'react';
import { ArrowUpRight, LoaderCircle, ShieldAlert } from 'lucide-react';
import { apiUrl } from '../lib/apiBase';
import { initTelegram } from '../lib/telegram';
import {
  isValidPublicCampaignId,
  surfAdNewTabCanComplete,
  surfAdVisitToken,
} from '../lib/surf-ad-route';

type ViewerState =
  | { kind: 'loading' }
  | {
      kind: 'ready';
      token: string;
      publicCampaignId: string;
      destinationUrl: string;
      mode: 'iframe' | 'new_tab';
      durationSeconds: number;
      startedAt: string;
    }
  | { kind: 'complete' }
  | { kind: 'unsupported'; message: string }
  | { kind: 'error'; message: string };

export function SurfAdViewerScreen({ publicCampaignId }: { publicCampaignId: string }) {
  const [state, setState] = useState<ViewerState>({ kind: 'loading' });
  const [frameLoaded, setFrameLoaded] = useState(false);
  const [websiteOpened, setWebsiteOpened] = useState(false);
  const [websiteReturned, setWebsiteReturned] = useState(false);
  const requestInFlight = useRef(false);

  useEffect(() => {
    initTelegram();
    if (!isValidPublicCampaignId(publicCampaignId)) {
      setState({ kind: 'error', message: 'This Surf Ad campaign link is invalid.' });
      return;
    }
    const token = surfAdVisitToken(window.location.hash);
    if (!token) {
      setState({ kind: 'error', message: 'This Surf Ad visit link is missing or invalid.' });
      return;
    }
    const mode = new URLSearchParams(window.location.search).get('mode') === 'new_tab'
      ? 'new_tab'
      : 'iframe';

    const controller = new AbortController();
    const timeout = window.setTimeout(() => controller.abort(), 8_000);
    void fetch(apiUrl('/api/surf-ad/visit/start'), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ token, publicCampaignId, mode }),
      credentials: 'omit',
      cache: 'no-store',
      referrerPolicy: 'no-referrer',
      signal: controller.signal,
    }).then(async (response) => {
      const payload: unknown = await response.json().catch(() => null);
      if (!response.ok || !payload || typeof payload !== 'object' ||
          !('publicCampaignId' in payload) || payload.publicCampaignId !== publicCampaignId ||
          !('viewingMode' in payload) || payload.viewingMode !== mode ||
          !('destinationUrl' in payload) ||
          typeof payload.destinationUrl !== 'string' ||
          !['http:', 'https:'].includes(new URL(payload.destinationUrl).protocol) ||
          !('viewingDurationSeconds' in payload) ||
          typeof payload.viewingDurationSeconds !== 'number' ||
          !('startedAt' in payload) || typeof payload.startedAt !== 'string' ||
          !Number.isFinite(Date.parse(payload.startedAt))) {
        throw new Error('This Surf Ad visit has expired or is no longer available.');
      }
      setState({
        kind: 'ready',
        token,
        publicCampaignId,
        destinationUrl: payload.destinationUrl,
        mode,
        durationSeconds: payload.viewingDurationSeconds,
        startedAt: payload.startedAt,
      });
    }).catch((error: unknown) => {
      const message = error instanceof DOMException && error.name === 'AbortError'
        ? 'The authorized website could not be loaded in time. Return to Telegram and skip or retry later.'
        : error instanceof Error
        ? error.message
        : 'The authorized Surf Ad website could not be opened.';
      setState({ kind: 'error', message });
    }).finally(() => window.clearTimeout(timeout));

    return () => {
      window.clearTimeout(timeout);
      controller.abort();
    };
  }, [publicCampaignId]);

  useEffect(() => {
    if (state.kind !== 'ready' || state.mode !== 'iframe' || frameLoaded) return;
    const timeout = window.setTimeout(() => {
      setState({
        kind: 'unsupported',
        message: 'The site did not finish loading. It may prohibit iframe embedding or require an unsupported browser feature. FaucetX will not switch this campaign to New Tab.',
      });
    }, 15_000);
    return () => window.clearTimeout(timeout);
  }, [state, frameLoaded]);

  useEffect(() => {
    if (state.kind !== 'ready' || state.mode !== 'new_tab') return;
    const markReturned = () => {
      if (document.visibilityState === 'visible') setWebsiteReturned(true);
    };
    window.addEventListener('focus', markReturned);
    document.addEventListener('visibilitychange', markReturned);
    return () => {
      window.removeEventListener('focus', markReturned);
      document.removeEventListener('visibilitychange', markReturned);
    };
  }, [state]);

  useEffect(() => {
    if (state.kind !== 'ready') return;
    let active = true;
    const tick = async () => {
      if (!active || requestInFlight.current || document.visibilityState !== 'visible') return;
      if (state.mode === 'iframe' && !frameLoaded) return;
      if (state.mode === 'new_tab' && !surfAdNewTabCanComplete(
        websiteOpened,
        websiteReturned,
        document.visibilityState === 'visible',
      )) return;
      requestInFlight.current = true;
      try {
        const heartbeat = await fetch(apiUrl('/api/surf-ad/visit/heartbeat'), {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ token: state.token, publicCampaignId: state.publicCampaignId }),
          credentials: 'omit',
          cache: 'no-store',
          referrerPolicy: 'no-referrer',
        });
        if (heartbeat.status === 410) {
          setState({ kind: 'error', message: 'This Surf Ad visit has expired or is no longer active.' });
          return;
        }
        if (!heartbeat.ok) return;
        const minimumElapsed = Date.now() >= Date.parse(state.startedAt) + state.durationSeconds * 1000;
        if (!minimumElapsed) return;
        const completion = await fetch(apiUrl('/api/surf-ad/visit/complete'), {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ token: state.token, publicCampaignId: state.publicCampaignId }),
          credentials: 'omit',
          cache: 'no-store',
          referrerPolicy: 'no-referrer',
        });
        if (completion.ok && active) setState({ kind: 'complete' });
      } catch {
        // A later visible heartbeat retries the server-authorized completion.
      } finally {
        requestInFlight.current = false;
      }
    };
    const interval = window.setInterval(() => void tick(), 4_000);
    const onVisibilityChange = () => void tick();
    document.addEventListener('visibilitychange', onVisibilityChange);
    void tick();
    return () => {
      active = false;
      window.clearInterval(interval);
      document.removeEventListener('visibilitychange', onVisibilityChange);
    };
  }, [state, frameLoaded, websiteOpened, websiteReturned]);

  return (
    <main className="flex min-h-[100dvh] flex-col bg-ink text-white">
      <header className="border-b border-white/10 px-4 py-3">
        <p className="text-sm font-bold">FaucetX Surf Websites</p>
        <p className="text-xs text-white/55">Viewing time and eligibility are verified by FaucetX.</p>
      </header>

      <section className="relative flex min-h-0 flex-1 flex-col">
        {state.kind === 'loading' && (
          <div role="status" className="absolute inset-0 z-10 flex flex-col items-center justify-center gap-3 bg-ink px-6 text-center">
            <LoaderCircle className="h-8 w-8 animate-spin text-violet-300" />
            <p className="text-sm text-white/75">Authorizing your Surf Website visit…</p>
          </div>
        )}

        {state.kind === 'ready' && state.mode === 'iframe' && (
          <>
            <div className="border-b border-white/10 px-4 py-2 text-center text-xs text-white/65">
              <span>
                {state.durationSeconds > 0
                  ? `Minimum server-verified viewing time: ${state.durationSeconds} seconds`
                  : 'No minimum viewing time'}
              </span>
            </div>
            <iframe
              title="Surf Ad advertiser website"
              src={state.destinationUrl}
              onLoad={() => setFrameLoaded(true)}
              onError={() => setState({
                kind: 'unsupported',
                message: 'The website could not be displayed in this viewer. It may prohibit embedding. FaucetX will not switch this campaign to New Tab.',
              })}
              referrerPolicy="no-referrer"
              sandbox="allow-forms allow-scripts allow-popups allow-popups-to-escape-sandbox"
              className="min-h-0 flex-1 border-0 bg-white"
            />
            <p className="border-t border-white/10 px-4 py-2 text-center text-xs text-white/55">
              The timer confirms an authorized visit session; it does not prove continuous human viewing.
            </p>
          </>
        )}

        {state.kind === 'ready' && state.mode === 'new_tab' && (
          <div className="m-auto max-w-lg space-y-4 px-6 py-10 text-center">
            <h1 className="text-lg font-bold">Open the advertiser website</h1>
            <p className="text-sm leading-6 text-white/65">
              The authorized site opens in a separate tab. Return to this page after viewing; completion is submitted automatically when the server-verified minimum time has elapsed.
            </p>
            <a
              href={state.destinationUrl}
              target="_blank"
              rel="noopener noreferrer"
              referrerPolicy="no-referrer"
              onClick={() => setWebsiteOpened(true)}
              className="inline-flex items-center gap-2 rounded-lg bg-violet-600 px-5 py-3 text-sm font-bold"
            >
              <ArrowUpRight className="h-4 w-4" />
              Visit Website
            </a>
          </div>
        )}

        {state.kind === 'complete' && (
          <div role="status" className="m-auto max-w-lg space-y-3 px-6 py-10 text-center">
            <h1 className="text-lg font-bold">Surf Task Successful!</h1>
            <p className="text-sm leading-6 text-white/65">Your reward has been credited to Earned Balance. A new task has been sent to Telegram when one is available.</p>
          </div>
        )}

        {(state.kind === 'unsupported' || state.kind === 'error') && (
          <div role="alert" className="m-auto max-w-lg space-y-4 px-6 py-10 text-center">
            <ShieldAlert className="mx-auto h-10 w-10 text-amber-300" />
            <h1 className="text-lg font-bold">
              {state.kind === 'unsupported' ? 'Website embedding unavailable' : 'Surf Ad visit unavailable'}
            </h1>
            <p className="text-sm leading-6 text-white/65">{state.message}</p>
            <button
              type="button"
              onClick={() => window.history.length > 1 && window.history.back()}
              className="rounded-xl bg-violet-600 px-5 py-3 text-sm font-bold"
            >
              Close Viewer
            </button>
          </div>
        )}
      </section>
    </main>
  );
}
