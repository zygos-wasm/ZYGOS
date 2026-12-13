//! x509.zig — RFC 5280 X.509 Certificate & ASN.1 DER Chain Validator
//!
//! Provides ASN.1 DER TLV parsing, X.509 v3 TBSCertificate extraction,
//! Subject Alternative Name (SAN) matching, BasicConstraints verification,
//! and cryptographic public key signature chaining for Web PKI and mutual TLS.

const std = @import("std");

pub const Asn1Tag = struct {
    pub const BOOLEAN: u8 = 0x01;
    pub const INTEGER: u8 = 0x02;
    pub const BIT_STRING: u8 = 0x03;
    pub const OCTET_STRING: u8 = 0x04;
    pub const NULL: u8 = 0x05;
    pub const OID: u8 = 0x06;
    pub const UTF8_STRING: u8 = 0x0C;
    pub const PRINTABLE_STRING: u8 = 0x13;
    pub const IA5_STRING: u8 = 0x16;
    pub const UTC_TIME: u8 = 0x17;
    pub const GENERALIZED_TIME: u8 = 0x18;
    pub const SEQUENCE: u8 = 0x30;
    pub const SET: u8 = 0x31;
    pub const CONTEXT_0: u8 = 0xA0;
    pub const CONTEXT_3: u8 = 0xA3;
};

pub const OID_ED25519 = "1.3.101.112";
pub const OID_RSA_ENCRYPTION = "1.2.840.113549.1.1.1";
pub const OID_SHA256_WITH_RSA = "1.2.840.113549.1.1.11";
pub const OID_ECDSA_WITH_SHA256 = "1.2.840.10045.4.3.2";
pub const OID_ECDSA_WITH_SHA384 = "1.2.840.10045.4.3.3";
pub const OID_EC_PUBLIC_KEY = "1.2.840.10045.2.1";

pub const OID_BASIC_CONSTRAINTS = "2.5.29.19";
pub const OID_KEY_USAGE = "2.5.29.15";
pub const OID_SUBJECT_ALT_NAME = "2.5.29.17";

pub const MAX_SAN_DNS_NAMES: usize = 16;

pub const Asn1Element = struct {
    tag: u8,
    data: []const u8,
    raw: []const u8,

    pub fn parse(bytes: []const u8) !Asn1Element {
        if (bytes.len < 2) return error.TruncatedAsn1;
        const tag = bytes[0];
        var idx: usize = 1;

        const first_len_byte = bytes[idx];
        idx += 1;

        var len: usize = 0;
        if ((first_len_byte & 0x80) == 0) {
            len = first_len_byte;
        } else {
            const num_len_bytes = first_len_byte & 0x7F;
            if (num_len_bytes == 0 or num_len_bytes > 4) return error.InvalidAsn1Length;
            if (num_len_bytes > bytes.len - idx) return error.TruncatedAsn1;
            if (bytes[idx] == 0) return error.InvalidAsn1Length;

            for (0..num_len_bytes) |_| {
                len = (len << 8) | bytes[idx];
                idx += 1;
            }
            if (len < 128) return error.InvalidAsn1Length;
        }

        if (len > bytes.len - idx) return error.TruncatedAsn1;
        return Asn1Element{
            .tag = tag,
            .data = bytes[idx .. idx + len],
            .raw = bytes[0 .. idx + len],
        };
    }
};

pub const Asn1Iterator = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn init(bytes: []const u8) Asn1Iterator {
        return .{ .bytes = bytes, .offset = 0 };
    }

    pub fn next(self: *Asn1Iterator) ?Asn1Element {
        if (self.offset >= self.bytes.len) return null;
        const elem = Asn1Element.parse(self.bytes[self.offset..]) catch return null;
        self.offset += elem.raw.len;
        return elem;
    }

    pub fn nextStrict(self: *Asn1Iterator) !?Asn1Element {
        if (self.offset >= self.bytes.len) return null;
        const elem = try Asn1Element.parse(self.bytes[self.offset..]);
        self.offset += elem.raw.len;
        return elem;
    }
};

pub const X509Certificate = struct {
    raw_der: []const u8,
    tbs_raw: []const u8,
    version: u32 = 0,
    serial_number: []const u8 = "",
    issuer_raw: []const u8 = "",
    subject_raw: []const u8 = "",
    issuer_common_name: []const u8 = "",
    subject_common_name: []const u8 = "",
    san_dns_name: []const u8 = "",
    has_san_extension: bool = false,
    san_dns_names: [MAX_SAN_DNS_NAMES][]const u8 = @splat(""),
    san_dns_count: usize = 0,
    not_before: i64 = 0,
    not_after: i64 = std.math.maxInt(i64),
    spki_algorithm: []const u8 = "",
    public_key_bytes: []const u8 = "",
    tbs_signature_algorithm: []const u8 = "",
    signature_algorithm: []const u8 = "",
    signature_bytes: []const u8 = "",
    is_ca: bool = false,
    path_len_constraint: ?u32 = null,
    has_key_usage: bool = false,
    key_cert_sign: bool = false,

    /// Parses an X.509 certificate from binary DER bytes
    pub fn parseDer(der_bytes: []const u8) !X509Certificate {
        var cert = X509Certificate{
            .raw_der = der_bytes,
            .tbs_raw = "",
        };

        const root_seq = try Asn1Element.parse(der_bytes);
        if (root_seq.tag != Asn1Tag.SEQUENCE) return error.InvalidCertificateStructure;
        if (root_seq.raw.len != der_bytes.len) return error.TrailingDerBytes;

        var root_it = Asn1Iterator.init(root_seq.data);

        const tbs_elem = (try root_it.nextStrict()) orelse return error.MissingTbsCertificate;
        if (tbs_elem.tag != Asn1Tag.SEQUENCE) return error.InvalidTbsCertificate;
        cert.tbs_raw = tbs_elem.raw;

        try cert.parseTbs(tbs_elem.data);

        const sig_alg_elem = (try root_it.nextStrict()) orelse return error.MissingSignatureAlgorithm;
        if (sig_alg_elem.tag != Asn1Tag.SEQUENCE or sig_alg_elem.data.len == 0) {
            return error.InvalidSignatureAlgorithm;
        }
        cert.signature_algorithm = sig_alg_elem.raw;

        if (!std.mem.eql(u8, cert.tbs_signature_algorithm, cert.signature_algorithm)) {
            return error.SignatureAlgorithmMismatch;
        }

        const sig_val_elem = (try root_it.nextStrict()) orelse return error.MissingSignatureValue;
        if (sig_val_elem.tag != Asn1Tag.BIT_STRING or sig_val_elem.data.len < 2 or sig_val_elem.data[0] != 0) {
            return error.InvalidSignatureValue;
        }
        cert.signature_bytes = sig_val_elem.data[1..];

        if (root_it.offset != root_seq.data.len) return error.TrailingDerBytes;

        return cert;
    }

    fn parseTbs(self: *X509Certificate, tbs_data: []const u8) !void {
        var it = Asn1Iterator.init(tbs_data);

        var current = (try it.nextStrict()) orelse return error.TruncatedTbs;
        if (current.tag == Asn1Tag.CONTEXT_0) {
            const ver_elem = try Asn1Element.parse(current.data);
            if (ver_elem.raw.len != current.data.len) return error.TrailingDerBytes;
            if (ver_elem.tag == Asn1Tag.INTEGER and ver_elem.data.len > 0) {
                self.version = ver_elem.data[0];
            } else {
                return error.InvalidTbsCertificate;
            }
            current = (try it.nextStrict()) orelse return error.TruncatedTbs;
        }

        if (current.tag != Asn1Tag.INTEGER) return error.InvalidTbsCertificate;
        self.serial_number = current.data;
        current = (try it.nextStrict()) orelse return error.TruncatedTbs;

        if (current.tag != Asn1Tag.SEQUENCE or current.data.len == 0) return error.InvalidTbsCertificate;
        self.tbs_signature_algorithm = current.raw;
        current = (try it.nextStrict()) orelse return error.TruncatedTbs;

        if (current.tag != Asn1Tag.SEQUENCE) return error.InvalidTbsCertificate;
        self.issuer_raw = current.raw;
        self.issuer_common_name = extractCommonName(current.data);
        current = (try it.nextStrict()) orelse return error.TruncatedTbs;

        if (current.tag != Asn1Tag.SEQUENCE) return error.InvalidTbsCertificate;
        var val_it = Asn1Iterator.init(current.data);
        const nb = (try val_it.nextStrict()) orelse return error.MissingValidityNotBefore;
        const na = (try val_it.nextStrict()) orelse return error.MissingValidityNotAfter;
        if (val_it.offset != current.data.len) return error.TrailingDerBytes;
        self.not_before = try parseTime(nb.data);
        self.not_after = try parseTime(na.data);
        current = (try it.nextStrict()) orelse return error.TruncatedTbs;

        if (current.tag != Asn1Tag.SEQUENCE) return error.InvalidTbsCertificate;
        self.subject_raw = current.raw;
        self.subject_common_name = extractCommonName(current.data);
        current = (try it.nextStrict()) orelse return error.TruncatedTbs;

        if (current.tag != Asn1Tag.SEQUENCE) return error.InvalidTbsCertificate;
        var spki_it = Asn1Iterator.init(current.data);
        const alg_elem = (try spki_it.nextStrict()) orelse return error.InvalidTbsCertificate;
        self.spki_algorithm = alg_elem.raw;
        const key_elem = (try spki_it.nextStrict()) orelse return error.InvalidTbsCertificate;
        if (key_elem.tag != Asn1Tag.BIT_STRING or key_elem.data.len < 2 or key_elem.data[0] != 0) {
            return error.InvalidPublicKey;
        }
        if (spki_it.offset != current.data.len) return error.TrailingDerBytes;
        self.public_key_bytes = key_elem.data[1..];

        while (try it.nextStrict()) |ext_ctx| {
            if (ext_ctx.tag == Asn1Tag.CONTEXT_3) {
                try self.parseExtensions(ext_ctx.data);
                if (it.offset != tbs_data.len) return error.TrailingDerBytes;
                break;
            }
        }
    }

    fn parseExtensions(self: *X509Certificate, ext_data: []const u8) !void {
        const ext_seq = try Asn1Element.parse(ext_data);
        if (ext_seq.tag != Asn1Tag.SEQUENCE or ext_seq.raw.len != ext_data.len) return error.InvalidExtension;
        var it = Asn1Iterator.init(ext_seq.data);
        while (try it.nextStrict()) |ext_entry| {
            if (ext_entry.tag != Asn1Tag.SEQUENCE) return error.InvalidExtension;
            var sub_it = Asn1Iterator.init(ext_entry.data);
            const oid_elem = (try sub_it.nextStrict()) orelse return error.InvalidExtension;
            if (oid_elem.tag != Asn1Tag.OID) return error.InvalidExtension;

            var is_critical = false;
            var val_elem = (try sub_it.nextStrict()) orelse return error.InvalidExtension;
            if (val_elem.tag == Asn1Tag.BOOLEAN) {
                if (val_elem.data.len != 1) return error.InvalidExtension;
                is_critical = (val_elem.data[0] != 0);
                val_elem = (try sub_it.nextStrict()) orelse return error.InvalidExtension;
            }
            if (val_elem.tag != Asn1Tag.OCTET_STRING or sub_it.offset != ext_entry.data.len) {
                return error.InvalidExtension;
            }

            if (std.mem.eql(u8, oid_elem.data, &[_]u8{ 0x55, 0x1D, 0x13 })) {
                const bc_seq = try Asn1Element.parse(val_elem.data);
                if (bc_seq.tag != Asn1Tag.SEQUENCE or bc_seq.raw.len != val_elem.data.len) return error.InvalidExtension;
                var bc_it = Asn1Iterator.init(bc_seq.data);
                if (try bc_it.nextStrict()) |first_elem| {
                    var path_elem_opt: ?Asn1Element = null;
                    if (first_elem.tag == Asn1Tag.BOOLEAN and first_elem.data.len == 1) {
                        self.is_ca = (first_elem.data[0] != 0);
                        path_elem_opt = try bc_it.nextStrict();
                    } else if (first_elem.tag == Asn1Tag.INTEGER) {
                        path_elem_opt = first_elem;
                    } else {
                        return error.InvalidExtension;
                    }
                    if (path_elem_opt) |path_elem| {
                        if (path_elem.tag != Asn1Tag.INTEGER or path_elem.data.len == 0 or path_elem.data.len > 4) {
                            return error.InvalidExtension;
                        }
                        var plen: u32 = 0;
                        for (path_elem.data) |pb| plen = (plen << 8) | pb;
                        self.path_len_constraint = plen;
                    }
                    if (bc_it.offset != bc_seq.data.len) return error.TrailingDerBytes;
                }
            } else if (std.mem.eql(u8, oid_elem.data, &[_]u8{ 0x55, 0x1D, 0x0F })) {
                const ku_bs = try Asn1Element.parse(val_elem.data);
                if (ku_bs.tag != Asn1Tag.BIT_STRING or ku_bs.data.len < 2 or ku_bs.data[0] > 7 or ku_bs.raw.len != val_elem.data.len) {
                    return error.InvalidExtension;
                }
                self.has_key_usage = true;
                self.key_cert_sign = (ku_bs.data[1] & 0x04) != 0;
            } else if (std.mem.eql(u8, oid_elem.data, &[_]u8{ 0x55, 0x1D, 0x11 })) {
                self.has_san_extension = true;
                const san_seq = try Asn1Element.parse(val_elem.data);
                if (san_seq.tag != Asn1Tag.SEQUENCE or san_seq.raw.len != val_elem.data.len) return error.InvalidExtension;
                var san_it = Asn1Iterator.init(san_seq.data);
                while (try san_it.nextStrict()) |san_item| {
                    if (san_item.tag == 0x82 and san_item.data.len > 0) {
                        if (self.san_dns_count < MAX_SAN_DNS_NAMES) {
                            self.san_dns_names[self.san_dns_count] = san_item.data;
                            self.san_dns_count += 1;
                            if (self.san_dns_name.len == 0) {
                                self.san_dns_name = san_item.data;
                            }
                        }
                    }
                }
            } else if (is_critical) {
                return error.UnsupportedCriticalExtension;
            }
        }
    }
};

fn extractCommonName(name_data: []const u8) []const u8 {
    var it = Asn1Iterator.init(name_data);
    while (it.next()) |set_elem| {
        if (set_elem.tag != Asn1Tag.SET) continue;
        var set_it = Asn1Iterator.init(set_elem.data);
        while (set_it.next()) |seq_elem| {
            if (seq_elem.tag != Asn1Tag.SEQUENCE) continue;
            var attr_it = Asn1Iterator.init(seq_elem.data);
            const oid_elem = attr_it.next() orelse continue;
            if (std.mem.eql(u8, oid_elem.data, &[_]u8{ 0x55, 0x04, 0x03 })) {
                if (attr_it.next()) |val_elem| {
                    return val_elem.data;
                }
            }
        }
    }
    return "";
}

fn parseTwoDigits(bytes: []const u8) !i64 {
    if (bytes.len < 2) return error.InvalidCertificateTime;
    const d0 = bytes[0];
    const d1 = bytes[1];
    if (d0 < '0' or d0 > '9' or d1 < '0' or d1 > '9') return error.InvalidCertificateTime;
    return @as(i64, d0 - '0') * 10 + @as(i64, d1 - '0');
}

fn daysFromCivil(y: i64, m: i64, d: i64) !i64 {
    if (m < 1 or m > 12 or d < 1 or d > 31) return error.InvalidCertificateTime;
    const adj_y = if (m <= 2) y - 1 else y;
    const era = @divFloor(if (adj_y >= 0) adj_y else adj_y - 399, 400);
    const yoe = @as(u64, @intCast(adj_y - era * 400));
    const doy = @as(u64, @intCast(@divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5))) + @as(u64, @intCast(d - 1));
    const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
}

fn parseTime(time_bytes: []const u8) !i64 {
    if (time_bytes.len == 15 and time_bytes[14] == 'Z') {
        const century = try parseTwoDigits(time_bytes[0..2]);
        const yr = try parseTwoDigits(time_bytes[2..4]);
        const full_year = century * 100 + yr;
        const month = try parseTwoDigits(time_bytes[4..6]);
        const day = try parseTwoDigits(time_bytes[6..8]);
        const hour = try parseTwoDigits(time_bytes[8..10]);
        const min = try parseTwoDigits(time_bytes[10..12]);
        const sec = try parseTwoDigits(time_bytes[12..14]);
        if (hour > 23 or min > 59 or sec > 59) return error.InvalidCertificateTime;
        const days = try daysFromCivil(full_year, month, day);
        return days * 86400 + hour * 3600 + min * 60 + sec;
    }
    if (time_bytes.len == 13 and time_bytes[12] == 'Z') {
        const year = try parseTwoDigits(time_bytes[0..2]);
        const full_year = if (year >= 50) 1900 + year else 2000 + year;
        const month = try parseTwoDigits(time_bytes[2..4]);
        const day = try parseTwoDigits(time_bytes[4..6]);
        const hour = try parseTwoDigits(time_bytes[6..8]);
        const min = try parseTwoDigits(time_bytes[8..10]);
        const sec = try parseTwoDigits(time_bytes[10..12]);
        if (hour > 23 or min > 59 or sec > 59) return error.InvalidCertificateTime;
        const days = try daysFromCivil(full_year, month, day);
        return days * 86400 + hour * 3600 + min * 60 + sec;
    }
    return error.InvalidCertificateTime;
}

pub const X509ChainValidator = struct {
    pub fn matchesHostname(cert: *const X509Certificate, hostname: []const u8) bool {
        if (hostname.len == 0) return false;
        // RFC 6125 Section 6.4.4: if SAN extension is present, never fall back to CN
        if (cert.has_san_extension or cert.san_dns_count > 0 or cert.san_dns_name.len > 0) {
            if (cert.san_dns_name.len > 0 and matchWildcard(cert.san_dns_name, hostname)) {
                return true;
            }
            for (cert.san_dns_names[0..cert.san_dns_count]) |entry| {
                if (entry.len > 0 and matchWildcard(entry, hostname)) {
                    return true;
                }
            }
            return false;
        }
        if (cert.subject_common_name.len > 0) {
            return matchWildcard(cert.subject_common_name, hostname);
        }
        return false;
    }

    fn matchWildcard(pattern: []const u8, host: []const u8) bool {
        if (std.mem.indexOfScalar(u8, pattern, '*') == null) {
            return std.ascii.eqlIgnoreCase(pattern, host);
        }
        if (pattern.len > 2 and std.mem.startsWith(u8, pattern, "*.")) {
            const suffix = pattern[1..]; // e.g. .example.com
            if (std.mem.indexOfScalar(u8, suffix, '*') != null) return false;
            if (std.mem.indexOfScalar(u8, suffix[1..], '.') == null) return false;
            if (host.len > suffix.len and std.ascii.endsWithIgnoreCase(host, suffix)) {
                const prefix = host[0 .. host.len - suffix.len];
                return prefix.len > 0 and std.mem.indexOfScalar(u8, prefix, '.') == null;
            }
        }
        return false;
    }

    /// Validates full X.509 certificate chain against trusted root CAs and peer hostname
    pub fn validateChain(
        chain: []const X509Certificate,
        trusted_root: *const X509Certificate,
        hostname: []const u8,
        now_unix_sec: i64,
    ) !void {
        if (chain.len == 0) return error.EmptyCertificateChain;
        if (!trusted_root.is_ca) return error.UntrustedCertificateAuthority;
        if (trusted_root.has_key_usage and !trusted_root.key_cert_sign) return error.UntrustedCertificateAuthority;
        if (now_unix_sec < trusted_root.not_before) return error.CertificateNotYetValid;
        if (now_unix_sec > trusted_root.not_after) return error.CertificateExpired;

        const leaf = &chain[0];
        if (!matchesHostname(leaf, hostname)) {
            return error.CertificateHostnameMismatch;
        }

        for (chain) |*cert| {
            if (now_unix_sec < cert.not_before) return error.CertificateNotYetValid;
            if (now_unix_sec > cert.not_after) return error.CertificateExpired;
        }

        if (chain.len > 1) {
            for (chain[1..], 0..) |*ca_cert, rem_intermediates| {
                if (!ca_cert.is_ca) return error.IntermediateNotCertificateAuthority;
                if (ca_cert.has_key_usage and !ca_cert.key_cert_sign) return error.IntermediateNotCertificateAuthority;
                if (ca_cert.path_len_constraint) |max_len| {
                    if (rem_intermediates > max_len) return error.PathLengthConstraintExceeded;
                }
            }
        }
        if (trusted_root.path_len_constraint) |max_len| {
            if (chain.len - 1 > max_len) return error.PathLengthConstraintExceeded;
        }

        for (chain, 0..) |*cert, i| {
            const issuer = if (i + 1 < chain.len) &chain[i + 1] else trusted_root;
            if (cert.issuer_raw.len > 0 or issuer.subject_raw.len > 0) {
                if (cert.issuer_raw.len == 0 or !std.mem.eql(u8, cert.issuer_raw, issuer.subject_raw)) {
                    return error.UntrustedCertificateAuthority;
                }
            } else {
                if (cert.issuer_common_name.len == 0 or issuer.subject_common_name.len == 0 or
                    !std.mem.eql(u8, cert.issuer_common_name, issuer.subject_common_name))
                {
                    return error.UntrustedCertificateAuthority;
                }
            }
            try verifySignature(issuer, cert);
        }
    }

    /// Verifies the cryptographic signature of cert.tbs_raw using issuer's public key
    pub fn verifySignature(issuer: *const X509Certificate, cert: *const X509Certificate) !void {
        if (cert.signature_bytes.len == 0) return error.MissingCertificateSignature;
        if (issuer.public_key_bytes.len == 0) return error.MissingIssuerPublicKey;
        if (cert.tbs_raw.len == 0) return error.MissingTbsCertificate;
        if (cert.raw_der.len > 0 and cert.signature_algorithm.len == 0) {
            return error.MissingSignatureAlgorithm;
        }
        if (cert.tbs_signature_algorithm.len > 0 and cert.signature_algorithm.len > 0 and
            !std.mem.eql(u8, cert.tbs_signature_algorithm, cert.signature_algorithm))
        {
            return error.SignatureAlgorithmMismatch;
        }

        var expected_ecdsa_p384 = false;
        if (cert.signature_algorithm.len > 0) {
            const alg_seq = Asn1Element.parse(cert.signature_algorithm) catch return error.UnsupportedSignatureAlgorithm;
            if (alg_seq.tag != Asn1Tag.SEQUENCE or alg_seq.raw.len != cert.signature_algorithm.len) {
                return error.UnsupportedSignatureAlgorithm;
            }
            var alg_it = Asn1Iterator.init(alg_seq.data);
            const oid_elem = alg_it.next() orelse return error.UnsupportedSignatureAlgorithm;
            if (oid_elem.tag != Asn1Tag.OID) return error.UnsupportedSignatureAlgorithm;

            const is_ed25519_oid = std.mem.eql(u8, oid_elem.data, "\x2B\x65\x70");
            const is_ecdsa256_oid = std.mem.eql(u8, oid_elem.data, "\x2A\x86\x48\xCE\x3D\x04\x03\x02");
            const is_ecdsa384_oid = std.mem.eql(u8, oid_elem.data, "\x2A\x86\x48\xCE\x3D\x04\x03\x03");
            if (!is_ed25519_oid and !is_ecdsa256_oid and !is_ecdsa384_oid) return error.UnsupportedSignatureAlgorithm;
            if (is_ed25519_oid and issuer.public_key_bytes.len != 32) return error.AlgorithmMismatch;
            if (is_ecdsa256_oid and (issuer.public_key_bytes.len != 65 and issuer.public_key_bytes.len != 33)) return error.AlgorithmMismatch;
            if (is_ecdsa384_oid and (issuer.public_key_bytes.len != 97 and issuer.public_key_bytes.len != 49)) return error.AlgorithmMismatch;
            expected_ecdsa_p384 = is_ecdsa384_oid;
        }

        if (issuer.public_key_bytes.len == 32 and cert.signature_bytes.len == 64) {
            const pk = std.crypto.sign.Ed25519.PublicKey.fromBytes(issuer.public_key_bytes[0..32].*) catch {
                return error.InvalidPublicKey;
            };
            const sig = std.crypto.sign.Ed25519.Signature.fromBytes(cert.signature_bytes[0..64].*);
            sig.verify(cert.tbs_raw, pk) catch return error.BadCertificateSignature;
            return;
        }

        if ((issuer.public_key_bytes.len == 65 or issuer.public_key_bytes.len == 33) and
            (issuer.public_key_bytes[0] == 0x04 or issuer.public_key_bytes[0] == 0x02 or issuer.public_key_bytes[0] == 0x03))
        {
            const pk = std.crypto.sign.ecdsa.EcdsaP256Sha256.PublicKey.fromSec1(issuer.public_key_bytes) catch {
                return error.InvalidPublicKey;
            };
            const sig = if (cert.signature_bytes.len == 64)
                std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature.fromBytes(cert.signature_bytes[0..64].*)
            else
                std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature.fromDer(cert.signature_bytes) catch return error.BadCertificateSignature;
            sig.verify(cert.tbs_raw, pk) catch return error.BadCertificateSignature;
            return;
        }

        if ((expected_ecdsa_p384 or cert.signature_algorithm.len == 0) and
            (issuer.public_key_bytes.len == 97 or issuer.public_key_bytes.len == 49) and
            (issuer.public_key_bytes[0] == 0x04 or issuer.public_key_bytes[0] == 0x02 or issuer.public_key_bytes[0] == 0x03))
        {
            const pk = std.crypto.sign.ecdsa.EcdsaP384Sha384.PublicKey.fromSec1(issuer.public_key_bytes) catch {
                return error.InvalidPublicKey;
            };
            const sig = if (cert.signature_bytes.len == 96)
                std.crypto.sign.ecdsa.EcdsaP384Sha384.Signature.fromBytes(cert.signature_bytes[0..96].*)
            else
                std.crypto.sign.ecdsa.EcdsaP384Sha384.Signature.fromDer(cert.signature_bytes) catch return error.BadCertificateSignature;
            sig.verify(cert.tbs_raw, pk) catch return error.BadCertificateSignature;
            return;
        }

        return error.UnsupportedSignatureAlgorithm;
    }
};

test "X509ChainValidator cryptographic verification" {
    const ca_seed: [32]u8 = @splat(0x55);
    const ca_kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(ca_seed);

    const tbs = "TEST_TBS_CERTIFICATE_DATA_PAYLOAD";
    const sig = try ca_kp.sign(tbs, null);
    var sig_bytes: [64]u8 = undefined;
    @memcpy(sig_bytes[0..32], &sig.r);
    @memcpy(sig_bytes[32..64], &sig.s);

    const root = X509Certificate{
        .raw_der = "",
        .tbs_raw = "",
        .subject_common_name = "Root CA",
        .issuer_common_name = "Root CA",
        .public_key_bytes = &ca_kp.public_key.bytes,
        .not_before = 0,
        .not_after = 2000,
        .is_ca = true,
    };

    const leaf = X509Certificate{
        .raw_der = "",
        .tbs_raw = tbs,
        .subject_common_name = "api.internal",
        .issuer_common_name = "Root CA",
        .signature_bytes = &sig_bytes,
        .not_before = 0,
        .not_after = 2000,
        .is_ca = false,
    };

    const chain = [_]X509Certificate{leaf};
    try X509ChainValidator.validateChain(&chain, &root, "api.internal", 100);

    var unk_leaf = leaf;
    unk_leaf.signature_bytes = "";
    try std.testing.expectError(error.MissingCertificateSignature, X509ChainValidator.verifySignature(&root, &unk_leaf));
}

test "X509Certificate parseDer with authentic ASN.1 DER payload" {
    const ca_seed: [32]u8 = @splat(0x77);
    const ca_kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(ca_seed);

    var tbs_buf: [256]u8 = undefined;
    var tbs_len: usize = 0;

    const ver = [_]u8{ 0xA0, 0x03, 0x02, 0x01, 0x02 };
    @memcpy(tbs_buf[tbs_len .. tbs_len + ver.len], &ver);
    tbs_len += ver.len;

    const serial = [_]u8{ 0x02, 0x01, 0x01 };
    @memcpy(tbs_buf[tbs_len .. tbs_len + serial.len], &serial);
    tbs_len += serial.len;

    const sig_alg = [_]u8{ 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70 };
    @memcpy(tbs_buf[tbs_len .. tbs_len + sig_alg.len], &sig_alg);
    tbs_len += sig_alg.len;

    const issuer = [_]u8{
        0x30, 0x14, 0x31, 0x12, 0x30, 0x10, 0x06, 0x03, 0x55, 0x04, 0x03, 0x0C, 0x09,
        'T',  'e',  's',  't',  ' ',  'R',  'o',  'o',  't',
    };
    @memcpy(tbs_buf[tbs_len .. tbs_len + issuer.len], &issuer);
    tbs_len += issuer.len;

    const validity = [_]u8{
        0x30, 0x1E,
        0x17, 0x0D,
        '2',  '4',
        '0',  '1',
        '0',  '1',
        '0',  '0',
        '0',  '0',
        '0',  '0',
        'Z',  0x17,
        0x0D, '2',
        '8',  '0',
        '1',  '0',
        '1',  '0',
        '0',  '0',
        '0',  '0',
        '0',  'Z',
    };
    @memcpy(tbs_buf[tbs_len .. tbs_len + validity.len], &validity);
    tbs_len += validity.len;

    const subject = [_]u8{
        0x30, 0x17, 0x31, 0x15, 0x30, 0x13, 0x06, 0x03, 0x55, 0x04, 0x03, 0x0C, 0x0C,
        's',  'e',  'r',  'v',  'e',  'r',  '.',  'l',  'o',  'c',  'a',  'l',
    };
    @memcpy(tbs_buf[tbs_len .. tbs_len + subject.len], &subject);
    tbs_len += subject.len;

    const spki_hdr = [_]u8{ 0x30, 0x2A, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x03, 0x21, 0x00 };
    @memcpy(tbs_buf[tbs_len .. tbs_len + spki_hdr.len], &spki_hdr);
    tbs_len += spki_hdr.len;
    @memcpy(tbs_buf[tbs_len .. tbs_len + 32], &ca_kp.public_key.bytes);
    tbs_len += 32;

    var full_tbs: [300]u8 = undefined;
    var full_tbs_len: usize = 0;
    full_tbs[0] = 0x30;
    if (tbs_len < 128) {
        full_tbs[1] = @intCast(tbs_len);
        full_tbs_len = 2;
    } else {
        full_tbs[1] = 0x81;
        full_tbs[2] = @intCast(tbs_len);
        full_tbs_len = 3;
    }
    @memcpy(full_tbs[full_tbs_len .. full_tbs_len + tbs_len], tbs_buf[0..tbs_len]);
    full_tbs_len += tbs_len;

    const sig = try ca_kp.sign(full_tbs[0..full_tbs_len], null);
    var sig_bytes: [64]u8 = undefined;
    @memcpy(sig_bytes[0..32], &sig.r);
    @memcpy(sig_bytes[32..64], &sig.s);

    var cert_der: [512]u8 = undefined;
    var der_len: usize = 0;

    const body_len = full_tbs_len + sig_alg.len + 3 + 64;
    cert_der[0] = 0x30;
    cert_der[1] = 0x81;
    cert_der[2] = @intCast(body_len);
    der_len = 3;

    @memcpy(cert_der[der_len .. der_len + full_tbs_len], full_tbs[0..full_tbs_len]);
    der_len += full_tbs_len;

    @memcpy(cert_der[der_len .. der_len + sig_alg.len], &sig_alg);
    der_len += sig_alg.len;

    cert_der[der_len] = 0x03;
    cert_der[der_len + 1] = 65;
    cert_der[der_len + 2] = 0x00;
    der_len += 3;
    @memcpy(cert_der[der_len .. der_len + 64], &sig_bytes);
    der_len += 64;

    const parsed = try X509Certificate.parseDer(cert_der[0..der_len]);
    try std.testing.expectEqualStrings("server.local", parsed.subject_common_name);
    try std.testing.expectEqualStrings("Test Root", parsed.issuer_common_name);
    try std.testing.expectEqual(@as(u8, 2), parsed.version);
    try std.testing.expect(parsed.not_before > 0);
    try std.testing.expect(parsed.not_after > parsed.not_before);
    try std.testing.expectEqual(@as(usize, 64), parsed.signature_bytes.len);
    try std.testing.expectEqual(@as(usize, 32), parsed.public_key_bytes.len);

    const root_cert = X509Certificate{
        .raw_der = "",
        .tbs_raw = "",
        .subject_common_name = "Test Root",
        .issuer_common_name = "Test Root",
        .public_key_bytes = &ca_kp.public_key.bytes,
        .not_before = 0,
        .not_after = 2000,
        .is_ca = true,
    };
    try X509ChainValidator.verifySignature(&root_cert, &parsed);
}
