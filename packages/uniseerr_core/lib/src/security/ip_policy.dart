import 'dart:io';

/// Parses an IPv4 or IPv6 literal (stripping optional square brackets and IPv6
/// zone identifier).
InternetAddress? parseIpAddress(String raw) {
  var candidate = raw.trim();
  if (candidate.isEmpty) {
    return null;
  }
  if (candidate.startsWith('[')) {
    if (!candidate.endsWith(']')) {
      return null;
    }
    candidate = candidate.substring(1, candidate.length - 1);
  }
  final zoneIndex = candidate.indexOf('%');
  if (zoneIndex >= 0) {
    candidate = candidate.substring(0, zoneIndex);
  }
  if (candidate.isEmpty) {
    return null;
  }
  return InternetAddress.tryParse(candidate);
}

/// Unwraps IPv4-mapped IPv6 addresses (`::ffff:x.x.x.x`) into their IPv4
/// equivalent. Returns [address] unchanged otherwise.
InternetAddress unwrapIpv4MappedAddress(InternetAddress address) {
  if (address.type != InternetAddressType.IPv6) {
    return address;
  }
  final bytes = address.rawAddress;
  if (bytes.length != 16) {
    return address;
  }
  var isMappedPrefix = true;
  for (var index = 0; index < 10; index++) {
    if (bytes[index] != 0) {
      isMappedPrefix = false;
      break;
    }
  }
  if (isMappedPrefix && bytes[10] == 0xff && bytes[11] == 0xff) {
    return InternetAddress.fromRawAddress(bytes.sublist(12, 16));
  }
  return address;
}

/// Returns `true` only if [address] is a globally routable public unicast IP
/// address.
///
/// Unwraps IPv4-mapped IPv6 addresses (`::ffff:x.x.x.x`) before evaluation and
/// rejects loopback, RFC1918, link-local, CGNAT/Tailscale (`100.64.0.0/10`),
/// unspecified (`0.0.0.0/8`, `::`), IPv4-compatible (`::/96`), unique-local
/// IPv6 (`fc00::/7`), site-local (`fec0::/10`), multicast, reserved/broadcast,
/// documentation, benchmarking, Teredo, 6to4, and NAT64 prefixes.
bool isPublicIpAddress(InternetAddress address) {
  final normalized = unwrapIpv4MappedAddress(address);
  final bytes = normalized.rawAddress;

  if (normalized.type == InternetAddressType.IPv4 && bytes.length == 4) {
    final a = bytes[0];
    final b = bytes[1];
    final c = bytes[2];

    if (a == 0) return false; // 0.0.0.0/8
    if (a == 10) return false; // 10.0.0.0/8
    if (a == 100 && b >= 64 && b <= 127) return false; // 100.64.0.0/10
    if (a == 127) return false; // 127.0.0.0/8
    if (a == 169 && b == 254) return false; // 169.254.0.0/16
    if (a == 172 && b >= 16 && b <= 31) return false; // 172.16.0.0/12
    if (a == 192 && b == 0 && c == 0) return false; // 192.0.0.0/24
    if (a == 192 && b == 0 && c == 2) return false; // 192.0.2.0/24
    if (a == 192 && b == 168) return false; // 192.168.0.0/16
    if (a == 198 && (b == 18 || b == 19)) return false; // 198.18.0.0/15
    if (a == 198 && b == 51 && c == 100) return false; // 198.51.100.0/24
    if (a == 203 && b == 0 && c == 113) return false; // 203.0.113.0/24
    if (a >= 224) return false; // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
    return true;
  }

  if (normalized.type == InternetAddressType.IPv6 && bytes.length == 16) {
    // ::/96 (unspecified ::, loopback ::1, IPv4-compatible ::x.x.x.x)
    var isZero96Prefix = true;
    for (var index = 0; index < 12; index++) {
      if (bytes[index] != 0) {
        isZero96Prefix = false;
        break;
      }
    }
    if (isZero96Prefix) return false;

    // 100::/64 (discard-only)
    if (bytes[0] == 0x01 &&
        bytes[1] == 0x00 &&
        bytes[2] == 0x00 &&
        bytes[3] == 0x00 &&
        bytes[4] == 0x00 &&
        bytes[5] == 0x00 &&
        bytes[6] == 0x00 &&
        bytes[7] == 0x00) {
      return false;
    }

    // 64:ff9b::/96 (NAT64 well-known prefix)
    if (bytes[0] == 0x00 &&
        bytes[1] == 0x64 &&
        bytes[2] == 0xff &&
        bytes[3] == 0x9b &&
        bytes[4] == 0x00 &&
        bytes[5] == 0x00 &&
        bytes[6] == 0x00 &&
        bytes[7] == 0x00 &&
        bytes[8] == 0x00 &&
        bytes[9] == 0x00 &&
        bytes[10] == 0x00 &&
        bytes[11] == 0x00) {
      return false;
    }

    // 64:ff9b:1::/48 (RFC 8215 local-use NAT64)
    if (bytes[0] == 0x00 &&
        bytes[1] == 0x64 &&
        bytes[2] == 0xff &&
        bytes[3] == 0x9b &&
        bytes[4] == 0x00 &&
        bytes[5] == 0x01) {
      return false;
    }

    // 2001:0000::/32 (Teredo)
    if (bytes[0] == 0x20 &&
        bytes[1] == 0x01 &&
        bytes[2] == 0x00 &&
        bytes[3] == 0x00) {
      return false;
    }

    // 2001:2::/48 (benchmarking)
    if (bytes[0] == 0x20 &&
        bytes[1] == 0x01 &&
        bytes[2] == 0x00 &&
        bytes[3] == 0x02 &&
        bytes[4] == 0x00 &&
        bytes[5] == 0x00) {
      return false;
    }

    // 2001:10::/28 (ORCHID) and 2001:20::/28 (ORCHIDv2)
    if (bytes[0] == 0x20 &&
        bytes[1] == 0x01 &&
        bytes[2] == 0x00 &&
        ((bytes[3] & 0xf0) == 0x10 || (bytes[3] & 0xf0) == 0x20)) {
      return false;
    }

    // 2001:db8::/32 (documentation)
    if (bytes[0] == 0x20 &&
        bytes[1] == 0x01 &&
        bytes[2] == 0x0d &&
        bytes[3] == 0xb8) {
      return false;
    }

    // 2002::/16 (6to4)
    if (bytes[0] == 0x20 && bytes[1] == 0x02) return false;

    // 3fff::/20 (RFC 9637 documentation)
    if (bytes[0] == 0x3f && bytes[1] == 0xff && (bytes[2] & 0xf0) == 0x00) {
      return false;
    }

    // fc00::/7 (unique-local IPv6)
    if ((bytes[0] & 0xfe) == 0xfc) return false;

    // fe80::/10 (link-local)
    if (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80) return false;

    // fec0::/10 (deprecated site-local)
    if (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0xc0) return false;

    // ff00::/8 (multicast)
    if (bytes[0] == 0xff) return false;

    return true;
  }

  return false;
}
