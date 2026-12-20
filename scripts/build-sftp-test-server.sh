#!/bin/bash
# TEST ONLY. This daemon accepts a synthetic password, never an OS password.
# It is not bundled with the app. Run only with the loopback fixture config.
set -euo pipefail
[[ $# -eq 2 ]] || { echo "Usage: $0 SOURCE_DIRECTORY OUTPUT_DIRECTORY" >&2; exit 2; }
sources=$(cd "$1" && pwd)
mkdir -p "$2"
output=$(cd "$2" && pwd)
printf '%s  %s\n' \
  56682a36bb92dcf4b4f016fd8ec8e74059b79a8de25c15d670d731e7d18e45f4 "$sources/openssh-10.3p1.tar.gz" \
  a8f84a39918ec6415ce765d9b429d313ba97b8143169c172e734b9514464f5b2 "$sources/openssl-3.5.8.tar.gz" | shasum -a 256 -c -
work=$(mktemp -d "${TMPDIR:-/tmp}/range-test-sshd.XXXXXX")
trap 'rm -rf "$work"' EXIT
tar -xzf "$sources/openssh-10.3p1.tar.gz" -C "$work"
# Cache the already pinned static OpenSSL build across fixture-only recipe changes.
ssl="$output/openssl"
if [[ ! -f "$ssl/lib/libcrypto.a" ]]; then
  tar -xzf "$sources/openssl-3.5.8.tar.gz" -C "$work"
  (
    cd "$work/openssl-3.5.8"
    ./Configure darwin64-arm64-cc no-shared no-tests no-dso no-legacy --prefix="$ssl" --openssldir="$ssl/config"
    make -j4
    make install_sw
  )
fi
python3 - "$work/openssh-10.3p1" <<'PY'
from pathlib import Path
import sys
root=Path(sys.argv[1])
p=root/'auth-passwd.c'; s=p.read_text(); needle='auth_password(struct ssh *ssh, const char *password)\n{'
assert s.count(needle)==1
s=s.replace('#include <pwd.h>', '#include <pwd.h>\n#include <unistd.h>')
s=s.replace(needle, needle+'''
    /* Disposable loopback fixture only: no system password lookup. */
    return ((Authctxt *)ssh->authctxt)->valid && ((Authctxt *)ssh->authctxt)->pw->pw_uid == getuid()
        && getenv("RC_SFTP_TEST_SERVER") != NULL
        && strcmp(password, "range-commander-synthetic-password") == 0;
''');p.write_text(s)
p=root/'sshd.c';s=p.read_text();needle='main(int ac, char **av)\n{';assert s.count(needle)==1
s=s.replace(needle,needle+'''
    if (getuid() == 0 || getenv("RC_SFTP_TEST_SERVER") == NULL) {
        fprintf(stderr, "TEST FIXTURE ONLY: non-root and RC_SFTP_TEST_SERVER required\\n");
        exit(1);
    }
''');p.write_text(s)
PY
(
  cd "$work/openssh-10.3p1"
  ./configure --prefix="$output" --libexecdir="$output" --sysconfdir="$output/config" \
    --with-ssl-dir="$ssl" --without-pam --without-audit --without-kerberos5 \
    --without-libedit --without-selinux --without-zlib --with-sandbox=no
  make -j4 sshd sshd-session sshd-auth
  cp sshd sshd-session sshd-auth "$output/"
)
echo 'Built test-only OpenSSH. Never install or expose this daemon to a network.'
