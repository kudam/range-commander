# Local FTP/FTPS test fixture

`ftp_test_server.py` is a loopback-only test server used by
`FTPConnectionServiceTests`; it is not app code or a production FTP
implementation. Tests bind to `127.0.0.1`, use the fixture-only username
`user` and password `test`, and never contact a remote host.

`server-cert.pem` and `server-key.pem` are a self-signed test certificate and
private key generated for `IP:127.0.0.1` / `localhost`. The positive FTPS test
explicitly trusts this certificate through a test-only backend initializer;
the negative test uses normal platform trust and checks rejection. These files
must remain test resources and must not be copied into the application bundle.

By default a session starts in the fixture root and `PWD` answers `/`. With
`--login-dir /home/user` it starts in that absolute directory instead, and
`PWD` answers with it, like a server that does not chroot its users. Absolute
command paths still address the fixture root.

MLST answers one path over the control connection with the same `lstat` facts
as MLSD (`250-`, one fact line, `250 End`; a missing path answers `550`), and
FEAT lists it. `--no-mlsd` makes the server reject MLSD and MLST with `500` and
answer `LIST` with Unix `ls -l` records, like a server without RFC 3659 machine
listings. `--no-mlst` rejects only MLST with `500`, and FEAT lists only MLSD.
A directory named `mlsd-denied` answers MLSD with `550`: a refused directory,
not a refused command. With `--raw-percent-names`, a `%XX` in a fixture name is
listed as that raw byte, so a test can serve a Latin-1 name that is not UTF-8
(APFS stores only UTF-8 names). In this mode commands use strict UTF-8 and
each path component matches the exact listed bytes. This lets two ASCII fixture
names stand for NFC and NFD siblings on APFS. The UTF-8 arguments in
`PATH.paths` preserve both spellings. Compare bytes, since Swift strings fold them. `--command-log PATH` appends each received
command name to `PATH`; `FTPTestServer.commands` reads it. Each accepted control
connection first appends the pseudo-command `CONNECT`, which
`FTPTestServer.controlConnectionCount` counts. `SIGUSR1` makes the server close
every open control connection and any data connection in progress, like a
server that ends idle or interrupted sessions; it then logs `DROP`.
`FTPTestServer.dropControlConnections()` sends it and waits for that entry.
`FTPTestServer.pause()` stops the server process with `SIGSTOP`, like a server
that no longer answers; `resume()` and `stop()` send `SIGCONT`.

FEAT also lists MFMT. `MFMT YYYYMMDDHHMMSS path` (UTC) sets the modification
time of a regular file and answers `213`; it first logs the pseudo-command
`MFMT-TARGET path`, which `FTPTestServer.modificationTimeTargets` reads.
`--no-mfmt` leaves MFMT out of FEAT and rejects the command with `500`;
`--mfmt-fails` keeps it in FEAT but answers every MFMT with `550`.

`CWD`, `SIZE`, `RETR` and `MFMT` follow a symbolic link, like vsftpd or ProFTPD,
but only when its resolved target stays inside the fixture root; a link that
leads outside it, or a broken one, answers `550`. MLSD, MLST and LIST report the link
itself (`type=OS.unix=slink`, or kind `l` with `name -> target`).

File and data commands (including EPSV) answer `530` until USER and a
successful PASS. A new USER resets the login, passive listener and pending
rename. With `--user-roots`, only `alice` and `bob` can log in, each in their
own directory. STOR opens relative to the verified parent directory and
rejects final symlinks, including dangling and in-tree links, with `550`
before starting the transfer. File transfers require regular files with a
single hard link. Existing files are truncated only after descriptor checks
and data connection setup.
