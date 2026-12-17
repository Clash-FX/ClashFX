#!/usr/bin/env python3
"""Keep certstore's trust-chain enumeration available on macOS 10.15."""
import hashlib
import os
import pathlib
import stat

MODULE = "github.com/tailscale/certstore"
VERSION = "v0.1.1-0.20260409135935-3638fb84b77d"
SOURCE_SHA256 = "4e2698e090e5cec688c4d7d3d5178d4233b070c47c60fbb9e73cf1430179c117"


def patch_certstore(root: pathlib.Path) -> None:
    path = root / "certstore_darwin.go"
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != SOURCE_SHA256:
        raise RuntimeError("Pinned certstore Darwin source changed; review the compatibility overlay")
    source = data.decode("utf-8")
    old = '#include <Security/Security.h>\n*/'
    new = '''#include <Security/Security.h>

// The legacy accessors return borrowed certificates. This trust object is local
// to one call and is not shared or reevaluated during enumeration. The array
// retains each certificate and follows the Create/Copy ownership convention.
static CFArrayRef clashfxCopyCertificateChain(SecTrustRef trust) {
    if (@available(macOS 12.0, *)) {
        return SecTrustCopyCertificateChain(trust);
    }
    CFIndex count = SecTrustGetCertificateCount(trust);
    if (count <= 0) return NULL;
    CFMutableArrayRef chain = CFArrayCreateMutable(kCFAllocatorDefault, count, &kCFTypeArrayCallBacks);
    if (!chain) return NULL;
    for (CFIndex i = 0; i < count; i++) {
        SecCertificateRef cert = SecTrustGetCertificateAtIndex(trust, i);
        if (!cert) { CFRelease(chain); return NULL; }
        CFArrayAppendValue(chain, cert);
    }
    return chain;
}
*/'''
    if source.count(old) != 1:
        raise RuntimeError("Pinned certstore C preamble changed")
    source = source.replace(old, new, 1)
    old = '\tpolicy := C.SecPolicyCreateSSL(0, nilCFStringRef)\n'
    new = old + '''\tif policy == 0 {
\t\treturn nil, errors.New("error creating certificate policy")
\t}
\tdefer C.CFRelease(C.CFTypeRef(policy))
'''
    if source.count(old) != 1:
        raise RuntimeError("Pinned certstore policy shape changed")
    source = source.replace(old, new, 1)
    old = '''\tif cfTrustErr != nilCFErrorRef {
\t\t// ignore the error since we only care about the chain, not trust validation.
\t}

\tcertChain := C.SecTrustCopyCertificateChain(trustRef)'''
    new = '''\tif cfTrustErr != nilCFErrorRef {
\t\t// Ignore the validation error, but release the owned error object.
\t\tC.CFRelease(C.CFTypeRef(cfTrustErr))
\t}

\tcertChain := C.clashfxCopyCertificateChain(trustRef)'''
    if source.count(old) != 1:
        raise RuntimeError("Pinned certstore evaluation shape changed")
    source = source.replace(old, new, 1)
    os.chmod(path, path.stat().st_mode | stat.S_IWUSR)
    path.write_text(source, encoding="utf-8")
