# Building Jerkgram 2.0.0

The public source tag is [v2.0.0](https://github.com/jerkgram/Jerkgram-iOS/tree/v2.0.0) for Build 243. It uses [Telegram for iOS 13.5](../UPSTREAM.md). The Xcode project is generated with the Telegram build system in this tree.

### 1. Get the tagged source

```sh
git clone --branch v2.0.0 --single-branch --recurse-submodules https://github.com/jerkgram/Jerkgram-iOS.git
cd Jerkgram-iOS
git submodule status --recursive
```

Git records 14 dependency revisions. See [submodules.tsv](submodules.tsv) for their paths, repositories and commits. If your checkout was made without submodules, run `git submodule update --init --recursive` at the tag. The source archive includes the same dependency list. A Git checkout is the simplest way to populate these directories.

### 2. Set up your build

Use the toolchain versions in [versions.json](../versions.json). Obtain [your own Telegram API credentials](https://core.telegram.org/api/obtaining_api_id), choose a distinct application identity and configure your own Apple development team. Keep developer-specific configuration outside the repository.

```sh
cp build-system/template_minimal_development_configuration.json ../jerkgram-local.json
```

Fill in your local copy of the template. The sample configuration and upstream test fixtures in the tree are for development. You must supply signing and provisioning appropriate for your own app.

### 3. Generate the project

Run from the checkout root on macOS with Xcode installed.

```sh
python3 build-system/Make/Make.py \
    --cacheDir="$HOME/telegram-bazel-cache" \
    generateProject \
    --configurationPath=../jerkgram-local.json \
    --xcodeManagedCodesigning
```

Select your development team and device in the generated project. The upstream app target is named Telegram. See the [upstream guide](https://github.com/TelegramMessenger/Telegram-iOS/blob/4334a025cfdfcbf10ed5d98d5f07914797e7c19f/README.md) for additional toolchain options.

### Scope

This describes an independent developer build. Build 243 was compiled on a Linux host with host-specific build adaptations. The public tree keeps the original Xcode build definitions. See [Source transparency](SOURCE_TRANSPARENCY.md) for the recorded differences. Local signing, bundle configuration, packaging and toolchain differences affect the final bytes. Use the published IPA checksum only for the unmodified download.

---

**Для сборки на macOS** клонируйте тег вместе с подмодулями. Укажите собственные данные приложения Telegram и команды Apple в локальной копии шаблона, затем создайте проект командой выше. Версии инструментов указаны в [versions.json](../versions.json). Контрольная сумма IPA относится к файлу из релиза до подписи.
