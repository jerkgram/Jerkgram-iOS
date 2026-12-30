# Source transparency

The [release record](../JERKGRAM_RELEASE.json) ties Jerkgram 2.0.0, Build 243, to one [Telegram revision](../UPSTREAM.md), the unsigned IPA and the public source files.

### What matches the app

- The application sources and resources come from the snapshot selected for Build 243. Swift and Objective-C sources are exported unchanged.
- The [dependency list](submodules.tsv) records the exact 14 Git submodule revisions. The public checkout resolves the relative tgcalls URL against its original Telegram organization.
- The root build files describe the native Xcode build. The release host used Linux-specific build rules and a compatibility header. The [build host patch](build243/host.patch) documents those differences relative to this tree. It does not include an SDK, a toolchain or a signing configuration.
- Private development logs, release automation, signing credentials and machine-specific settings are outside this snapshot. Upstream example files, public certificates and test fixtures remain where the upstream tree uses them.

### Verify the files

1. Compare the downloaded files with [SHA256SUMS.txt](https://github.com/jerkgram/Jerkgram-iOS/releases/download/v2.0.0/SHA256SUMS.txt) as described in the [release guide](RELEASES.md).
2. The source archive includes [public-source-manifest.json](../public-source-manifest.json). Each regular file has a size, an executable flag and a SHA-256 digest. A symbolic link is hashed as the UTF-8 bytes of its target string.
3. The manifest excludes itself and the release record. The release record is attached separately and is also in the tagged tree. This lets it include the hash of the archive without a circular dependency.
4. Submodule checkouts are separate repositories. Their commits are listed in the manifest and in the tagged Git tree. The archive carries the pin list, without the contents of those external repositories.

### Что входит в снимок

Исходники приложения и ресурсы взяты из снимка сборки 243. В корне сохранены правила сборки для Xcode. Отличия файлов сборки на Linux записаны в [отдельном файле](build243/host.patch). Версии внешних зависимостей приведены в [списке подмодулей](submodules.tsv). Чтобы получить зависимости, клонируйте тег вместе с подмодулями по [инструкции](BUILDING.md).

Архив содержит манифест файлов. Описание релиза приложено отдельно и входит в тег. Контрольные суммы проверяют целостность скачанных файлов. Они не гарантируют побайтовое совпадение при самостоятельной сборке или повторной подписи.
