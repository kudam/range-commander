# Archive reader fixtures

These small binary archives are extracted from the official libarchive 3.8.9 source release (`ThirdParty/LibArchive/libarchive-3.8.9.tar.gz`), from `libarchive/test/`. The source `.uu` files were decoded with `uudecode`; archive contents and formats were not modified.

| Local fixture | Upstream fixture | Upstream test | Format / encoding |
|---|---|---|---|
| `libarchive-rar4.rar` | `test_read_format_rar.rar.uu` | `test_read_format_rar.c` | RAR v2.0; includes regular files, directories, and a symlink entry |
| `libarchive-rar5-stored.rar` | `test_read_format_rar5_stored_manyfiles.rar.uu` | `test_read_format_rar5.c` | RAR5 stored entries |
| `libarchive-7zip-copy.7z` | `test_read_format_7zip_copy.7z.uu` | `test_read_format_7zip.c` | 7-Zip copy/stored entry, no optional compression codec required |
| `libarchive-zip-traditional-encryption.zip` | `test_read_format_zip_traditional_encryption_data.zip.uu` | `test_read_format_zip_traditional_encryption_data.c` | ZIP, two deflated entries with traditional PKWARE (ZipCrypto) encryption; test password `12345678` |
| `libarchive-zip-winzip-aes256.zip` | `test_read_format_zip_winzip_aes256.zip.uu` | `test_read_format_zip_winzip_aes.c` | ZIP, one entry with WinZip AES-256 encryption; test password `password` |
| `libarchive-7zip-encryption.7z` | `test_read_format_7zip_encryption.7z.uu` | `test_read_format_7zip_encryption_data.c` | 7-Zip with encrypted data, readable headers (libarchive cannot decrypt it) |
| `libarchive-rar5-encrypted.rar` | `test_read_format_rar5_encrypted.rar.uu` | `test_read_format_rar_encryption.c` | RAR5 with plain and encrypted entries, readable headers (libarchive cannot decrypt it) |
| `libarchive-zip-strong-encryption-partially.zip` | `test_read_format_zip_encryption_partially.zip.uu` | `test_read_format_zip_encryption_partially.c` | ZIP, one plain entry and one with PKWARE strong encryption (libarchive cannot decrypt it); upstream password `12345678` |
| `libarchive-zip-strong-encryption-header.zip` | `test_read_format_zip_encryption_header.zip.uu` | `test_read_format_zip_encryption_header.c` | ZIP with PKWARE strong encryption and an encrypted central directory (libarchive cannot read it); upstream password `12345678` |

The passwords are the public test values from the upstream tests, not secrets.

The archives and associated upstream test data are distributed under the BSD 2-Clause license. Copyright notices in the upstream test files:

- RAR v2 fixture: Copyright (c) 2003-2007 Tim Kientzle; 2011 Andres Mejia; 2011-2012 Michihiro Nakajima.
- RAR5 fixture: Copyright (c) 2018 Grzegorz Antoniak.
- 7-Zip fixture: Copyright (c) 2011 Michihiro Nakajima.
- Encrypted ZIP fixtures: Copyright (c) 2013 Konrad Kleine; 2014 Michihiro NAKAJIMA.
- Encrypted 7-Zip fixture: Copyright (c) 2013 Konrad Kleine.
- Strong-encryption ZIP fixtures: Copyright (c) 2013 Konrad Kleine.
- Encrypted RAR5 fixture: Copyright (c) 2003-2018 (as stated in `test_read_format_rar_encryption.c`, without a named holder).

Redistribution and use in source and binary forms, with or without modification, are permitted provided that the applicable copyright notice, this list of conditions, and the following disclaimer are retained. Source redistributions must retain the copyright notice, conditions, and disclaimer. Binary redistributions must reproduce them in documentation or other materials.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE, ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
