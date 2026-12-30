import { lookup as dnsLookup } from "node:dns/promises";
import { BlockList, isIP } from "node:net";

type ResolvedAddress = { address: string; family: number };
type Resolver = (hostname: string) => Promise<ResolvedAddress[]>;

const blockedIpv4 = new BlockList();
for (const [range, prefix] of [
  ["0.0.0.0", 8],
  ["10.0.0.0", 8],
  ["100.64.0.0", 10],
  ["127.0.0.0", 8],
  ["169.254.0.0", 16],
  ["172.16.0.0", 12],
  ["192.0.0.0", 24],
  ["192.0.2.0", 24],
  ["192.168.0.0", 16],
  ["198.18.0.0", 15],
  ["198.51.100.0", 24],
  ["203.0.113.0", 24],
  ["224.0.0.0", 4],
  ["240.0.0.0", 4],
] as const) {
  blockedIpv4.addSubnet(range, prefix, "ipv4");
}

const blockedIpv6 = new BlockList();
for (const [range, prefix] of [
  ["::", 128],
  ["::1", 128],
  ["fc00::", 7],
  ["fe80::", 10],
  ["ff00::", 8],
  ["2001:db8::", 32],
  ["2001::", 23],
  ["64:ff9b::", 96],
  ["64:ff9b:1::", 48],
] as const) {
  blockedIpv6.addSubnet(range, prefix, "ipv6");
}

export function isPublicSurfAdAddress(address: string): boolean {
  const family = isIP(address);
  if (family === 4) return !blockedIpv4.check(address, "ipv4");
  if (family !== 6) return false;
  const normalized = address.toLowerCase();
  const mappedIpv4 = /^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$/.exec(normalized)?.[1];
  if (mappedIpv4) return isPublicSurfAdAddress(mappedIpv4);
  const firstWord = Number.parseInt(normalized.split(":")[0] ?? "", 16);
  return firstWord >= 0x2000 && firstWord <= 0x3fff &&
    !blockedIpv6.check(normalized, "ipv6");
}

async function resolveAll(hostname: string): Promise<ResolvedAddress[]> {
  return await dnsLookup(hostname, { all: true, verbatim: true });
}

export async function normalizeSurfAdDestination(
  input: string,
  resolver: Resolver = resolveAll,
): Promise<string> {
  let destination: URL;
  try {
    destination = new URL(input.trim());
  } catch {
    throw new Error("Enter a valid website URL.");
  }
  if (
    !["http:", "https:"].includes(destination.protocol) ||
    destination.username ||
    destination.password ||
    destination.hostname.length === 0 ||
    destination.port === "0" ||
    destination.hostname.endsWith(".") ||
    destination.hostname === "localhost" ||
    destination.hostname.endsWith(".localhost") ||
    destination.hostname.endsWith(".local") ||
    destination.hostname.endsWith(".internal") ||
    destination.hostname.endsWith(".test") ||
    destination.hostname.endsWith(".invalid")
  ) {
    throw new Error("Only public HTTP or HTTPS website URLs are allowed.");
  }
  destination.hostname = destination.hostname.toLowerCase();

  const literalFamily = isIP(destination.hostname.replace(/^\[|\]$/g, ""));
  const addresses = literalFamily
    ? [{ address: destination.hostname.replace(/^\[|\]$/g, ""), family: literalFamily }]
    : await resolver(destination.hostname);
  if (
    addresses.length === 0 ||
    addresses.some(({ address }) => !isPublicSurfAdAddress(address))
  ) {
    throw new Error("This website resolves to a private, reserved, or unsupported network address.");
  }
  return destination.toString();
}
