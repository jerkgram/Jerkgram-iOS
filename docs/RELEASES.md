# Install and verify · Установка и проверка

[**Jerkgram 2.0.0 · Build 243**](https://github.com/jerkgram/Jerkgram-iOS/releases/tag/v2.0.0) · iOS 15+ · Telegram 13.5

Download the unsigned IPA from the release page and verify it **before signing**. Install with your signing tool or add the [official source](https://jerkgram.app/altstore-source.json) to AltStore Classic or SideStore. Keep the official Telegram app installed for push notifications. The apps can coexist.

Скачайте IPA без подписи со страницы релиза и проверьте его **до подписания**. Используйте свой инструмент подписи или добавьте [официальный источник](https://jerkgram.app/altstore-source.json) в AltStore Classic или SideStore. Для push-уведомлений можно оставить официальный Telegram на том же устройстве.

| File · Файл | Purpose · Назначение |
|---|---|
| [Jerkgram-2.0.0.ipa](https://github.com/jerkgram/Jerkgram-iOS/releases/download/v2.0.0/Jerkgram-2.0.0.ipa) | App for signing · Приложение для подписи |
| [Jerkgram-2.0.0-source.tar.xz](https://github.com/jerkgram/Jerkgram-iOS/releases/download/v2.0.0/Jerkgram-2.0.0-source.tar.xz) | Source snapshot · Архив исходников |
| [public-source-manifest.json](../public-source-manifest.json) | Per-file hashes · Контрольные суммы файлов |
| [JERKGRAM_RELEASE.json](../JERKGRAM_RELEASE.json) | Release record · Описание сборки |
| [SHA256SUMS.txt](https://github.com/jerkgram/Jerkgram-iOS/releases/download/v2.0.0/SHA256SUMS.txt) | SHA-256 for the four files above · SHA-256 четырёх файлов выше |

## IPA · SHA-256

`02a5d27b2121d04226eb917a587f895a1f1f73facf3bc56686f659bd4b6017bf`

**macOS**

```sh
shasum -a 256 Jerkgram-2.0.0.ipa
```

**Linux**

```sh
sha256sum Jerkgram-2.0.0.ipa
```

**Windows PowerShell**

```powershell
Get-FileHash -Algorithm SHA256 .\Jerkgram-2.0.0.ipa
```

Compare all 64 characters, ignoring case. Signing changes the file and its hash. GitHub’s automatically generated ZIP and TAR.GZ archives have their own contents and checksums. The source hash in the release record applies to the attached `.tar.xz` only.

Сверьте все 64 символа без учёта регистра. Подпись изменит файл и его хеш. Контрольная сумма исходников в описании релиза относится только к приложенному `.tar.xz`. У автоматически созданных GitHub архивов ZIP и TAR.GZ другие состав и контрольные суммы.

[Build instructions](BUILDING.md) · [Source transparency](SOURCE_TRANSPARENCY.md) · [Previous releases](HISTORY.md)
