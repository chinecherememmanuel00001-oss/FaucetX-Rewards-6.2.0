import { useEffect, useState } from 'react';
import { apiUrl } from '../lib/apiBase';
import { supabase } from '../lib/supabase';

type VerificationState = 'verifying' | 'success' | 'failed';

export function CountryVerificationScreen({ onVerified }: { onVerified: () => void }) {
  const [state, setState] = useState<VerificationState>('verifying');
  const [message, setMessage] = useState('Verifying your country securely…');

  useEffect(() => {
    let active = true;
    void (async () => {
      try {
        const session = (await supabase.auth.getSession()).data.session;
        if (!session) throw new Error('Sign in before verifying your country.');
        const response = await fetch(apiUrl('/api/surf-ad/country/verify'), {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Authorization: `Bearer ${session.access_token}`,
          },
          credentials: 'omit',
          cache: 'no-store',
        });
        const payload = await response.json().catch(() => null) as Record<string, unknown> | null;
        if (!active) return;
        if (!response.ok || payload?.success !== true) {
          setState('failed');
          setMessage(typeof payload?.error === 'string'
            ? payload.error
            : 'Your country could not be verified from this connection.');
          return;
        }
        setState('success');
        setMessage(`Country verification complete: ${String(payload.country_code)}.`);
      } catch (error) {
        if (!active) return;
        setState('failed');
        setMessage(error instanceof Error ? error.message : 'Country verification failed.');
      }
    })();
    return () => { active = false; };
  }, []);

  return (
    <div className="min-h-[100dvh] bg-ink text-white flex items-center justify-center p-6">
      <div className="max-w-sm w-full rounded-2xl border border-white/10 bg-white/5 p-6 text-center">
        <h1 className="text-xl font-bold mb-3">Surf Ad country verification</h1>
        <p className="text-sm text-white/70 mb-5">{message}</p>
        {state === 'success' && (
          <button type="button" onClick={onVerified} className="w-full rounded-xl bg-brand-success/20 py-3 font-semibold">
            Return to Surf Websites
          </button>
        )}
        {state === 'failed' && (
          <button type="button" onClick={() => window.location.reload()} className="w-full rounded-xl bg-white/10 py-3 font-semibold">
            Try again
          </button>
        )}
      </div>
    </div>
  );
}
