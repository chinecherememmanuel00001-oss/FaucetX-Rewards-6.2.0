const configuredApiBase = (import.meta.env?.VITE_API_BASE_URL as string | undefined)?.trim();

export function apiUrl(path: string): string {
  return resolveApiUrl(path, configuredApiBase);
}

export function resolveApiUrl(path: string, configuredBase?: string): string {
  if (!configuredBase) return path;

  const base = configuredBase.trim().replace(/\/+$/, '');
  return `${base}/${path.replace(/^\/+/, '')}`;
}

export function resolveApiOrigin(apiPath: string, pageOrigin: string): string {
  return new URL(apiPath, pageOrigin).origin;
}
