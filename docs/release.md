# Выпуск «Места» для macOS

Это инструкция для разработчика, который публикует приложение вне Mac App Store. Пользователю готового ZIP достаточно macOS 13 или новее.

Процесс проверен с Xcode 27.3, XcodeGen 2.46 и Python 3. Для ручной публикации из Терминала понадобится GitHub CLI. Выполняйте команды из корня репозитория в одном окне Терминала. При ошибке остановитесь до следующего шага.

## 1. Соберите локальный архив

Начните с чистой рабочей копии коммита, который собираетесь выпустить. Сверьте версию и номер сборки в `src/Info.plist` с установщиком и тестами. Пока Apple проверяет сборку, оставьте эти исходники без изменений.

```bash
xcrun xcodebuild -version
xcodegen --version
git status --short
commit=$(git rev-parse HEAD)
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' src/Info.plist)
d="$PWD/build/direct"
./tests/test.sh
./scripts/archive.sh "$d"
plutil -p "$d/Mesto.xcarchive/Info.plist"
```

[Сборщик](../scripts/archive.sh) создаёт временный проект из [шаблона XcodeGen](../scripts/archive.yml), собирает обе архитектуры и проверяет подпись ad hoc, Hardened Runtime, значок и шаблон отчёта. Архив остаётся в `build/direct/Mesto.xcarchive`. Для повторной сборки укажите новую папку в переменной `d`. Сборщик работает локально, без авторизации в Apple и отправки приложения.

Если Xcode установлен в другом месте, задайте `DEVELOPER_DIR` для текущего Терминала. Глобальные настройки Xcode менять не нужно.

## 2. Подтвердите команду разработчиков

В Xcode откройте **Settings → Apple Accounts**. Проверьте, что в вашем аккаунте выбрана команда с доступом к [облачной подписи Developer ID](https://developer.apple.com/help/account/certificates/cloud-managed-certificates/). Для неё нужен Account Holder или администратор с [соответствующим разрешением](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/).

```bash
plutil -p scripts/ExportOptions.plist
```

Для официального выпуска `teamID` должен быть `YBBAN7R28K`, а идентификатор приложения в архиве — `local.mesto.diskreport`. Пустое поле Team у исходного архива ожидаемо. Команду для подписи задаёт [ExportOptions.plist](../scripts/ExportOptions.plist). В чужом форке при использовании своей команды согласуйте идентификатор команды также с проверками в упаковщике и установщике.

## 3. Подпишите и отправьте на проверку Apple

**Следующая команда отправляет приложение в Apple.** Xcode использует выбранную команду, автоматическую подпись Developer ID Application и [Direct Distribution](https://developer.apple.com/documentation/xcode/customizing-your-distribution-method). В этом процессе достаточно входа в Xcode и доступа команды к облачной подписи. Отдельный профиль `notarytool` не нужен.

```bash
xcrun xcodebuild -exportArchive \
  -archivePath "$d/Mesto.xcarchive" \
  -exportOptionsPlist "$PWD/scripts/ExportOptions.plist" \
  -exportPath "$d/upload" \
  -allowProvisioningUpdates
```

Сохраните исходный архив. Дождитесь подтверждения Apple о завершении [нотариальной проверки](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution). После принятия экспортируйте приложение из того же архива и проверьте команду разработчиков, подпись, билет и решение Gatekeeper.

```bash
xcrun xcodebuild -exportNotarizedApp \
  -archivePath "$d/Mesto.xcarchive" \
  -exportPath "$d/notarized"
app="$d/notarized/Место.app"
codesign --display --verbose=4 "$app" 2>&1 | grep -E '^(Identifier|TeamIdentifier|Timestamp)='
codesign --verify --strict --all-architectures "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=4 "$app"
```

## 4. Упакуйте и проверьте выпуск

Используйте экспортированное приложение с прикреплённым билетом. Параметр `--notarized-app` сохраняет подпись и билет. Без этого параметра упаковщик создаёт тестовую сборку ad hoc с тем же именем ZIP.

```bash
python3 scripts/release.py src dist --notarized-app "$d/notarized/Место.app"
(cd dist && shasum -a 256 -c "Mesto-$version.zip.sha256")
/bin/bash tests/install.sh "$PWD/dist/Mesto-$version.zip" --signed
```

Упаковщик проверяет Developer ID команды, версию, обе архитектуры и содержимое после распаковки. Тест установщика использует временную домашнюю папку. Сохраняйте только проверенные ZIP и контрольную сумму для публикации. Архив Xcode, его журналы и учётные данные остаются локально.

## 5. Опубликуйте вручную

Убедитесь, что рабочая копия чистая, текущий коммит совпадает со сборкой, а CI прошёл для него в `main`. Создайте тег выпуска и отправьте его в репозиторий.

```bash
git status --short
test "$(git rev-parse HEAD)" = "$commit" &&
  git tag -a "v$version" "$commit" -m "Место $version" &&
  git push origin "refs/tags/v$version"
```

Дождитесь успешной проверки тега. GitHub Actions сохраняет тестовые архивы с пометкой `ad-hoc-test-only` на два дня. Публикация выполняется вручную из локальной папки `dist` после проверки подписанного ZIP.

```bash
gh release create "v$version" --verify-tag --generate-notes \
  --title "Место $version" \
  "dist/Mesto-$version.zip" \
  "dist/Mesto-$version-source.zip" \
  "dist/Mesto-$version.zip.sha256"
```
