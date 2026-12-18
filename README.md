# freeturn-ios

## Эксперимент: восстановление после смены физической сети

Ветка `experiment/physical-path-recovery` основана на `fix/tunnel-recovery` и собирается с закреплённым Go-ядром `806e40f6eca9bd8d8fcbe4587c78f1686e8bdf68`. Расширение сравнивает используемый физический транспорт (`ethernet`, `wifi`, `cellular`), пропускает первые 3 секунды событий и подтверждает смену через 2 секунды. Появление дополнительных интерфейсов, включая `utun`, не должно пересоздавать TURN allocation. Смена сети внутри одного типа транспорта определяется проверками здоровья трафика.

Короткое пробуждение сбрасывает таймеры восстановления; после паузы от 60 секунд вызывается проверка TURN в Go-ядре. Если запрос на восстановление отдельных потоков ничего не перезапустил, контроллер даёт ядру время на собственное повторное подключение без фиктивного 75-секундного ожидания.

При проверке на устройстве полезны сценарии: старт с доступными Wi-Fi и LTE; появление `utun` и фоновой cellular-сети; переход Wi-Fi ↔ LTE; короткая блокировка экрана и сон дольше минуты; потеря одного TURN-потока. Ожидаемый лог при настоящем переходе: `[EXT] physical network wifi -> cellular` и одно восстановление. При появлении только дополнительного интерфейса такой строки быть не должно.

iOS-клиент для [free-turn-proxy](https://github.com/purkalolka/free-turn-proxy) (Network Extension, packet tunnel).

Приложение принимает два значения:

- `freeturn://...` — share-ссылка (peer, ключ обфускации, WireGuard/AmneziaWG-конфиг внутри);
- ссылка на звонок VK или гостевое приглашение VK WorkSpace. Для `freeturn://` ссылки с провайдером `direct` ссылка на звонок не нужна.

Сборка — GitHub Actions (`iOS unsigned IPA`): собирает `Mobile.xcframework` из ядра
`purkalolka/free-turn-proxy`, архивирует приложение без подписи и публикует `FreeTurn-unsigned.ipa`
в Releases. Дальше IPA подписывается своим сертификатом (с capability Network Extension → Packet Tunnel).

Bundle ID: `com.purkalolka.freeturn` и `com.purkalolka.freeturn.tunnel`, app group
`group.com.purkalolka.freeturn` (см. `project.yml`, `Shared/SharedLog.swift`, `FreeTurn/VPNController.swift`).

## Канал связи приложение ↔ расширение

Основной транспорт — loopback TCP (`127.0.0.1`, порты `47831–47840`), JSON-lines:
расширение слушает, приложение подключается. По каналу идут лог, счётчик потоков,
captcha URL и команды (`snapshot`, `clear`, `reconnect`). Он не зависит от App Group,
provisioning profile и `sendProviderMessage`, поэтому работает и при подписи сторонним
подписантом. Файловый лог в App Group и IPC остались как резервные источники.
Код: `Shared/ControlProtocol.swift`, `FreeTurn/ControlClient.swift`,
`FreeTurnTunnel/ControlServer.swift`.

## Фоновое поведение и восстановление

Пока туннель поднят, процесс расширения — долгоживущий, а приложение в фоне (и закрытым)
не участвует: `UIBackgroundModes`, `BGTaskScheduler` и фоновых сессий нет. Поэтому всё
восстановление живёт в расширении — `FreeTurnTunnel/RecoveryController.swift`.

- Здоровье снимается каждые 2 с: `state`, `streams/total`, `rx/tx`; возраст WireGuard
  handshake — раз в 10 с (`MobileTunnelStats()` — это IPC-чтение всего устройства).
- Триггеры: 0 потоков — 3 с; потеряна половина и больше — 10 с; один-два потока — 20 с;
  `tx` без `rx` — 8 с и не меньше 4 КБ отправлено (один медленный запрос не считается);
  handshake старше 140 с при трафике; смена физического пути (`NEProvider.defaultPath` +
  `NWPathMonitor`) и `wake()` — сразу.
- Действия: при частичной деградации — `MobileEnsureStreams()`, то есть перезапуск только
  залипших потоков (ядро сравнивает их с соседями: поток отправлял, ничего не получил, а
  другие получают). Полный `MobileReconnect()` — только когда мертвы все потоки, сменилась
  сеть или сессия «зависла в connecting»; тогда пересобираются все TURN-аллокации, но
  туннель, fd и ключи WireGuard остаются. Дальше — остановка сессии и старт на новом `dup`
  tun-fd, в конце `cancelTunnelWithError` и свежий процесс через on-demand.
- Начатое восстановление не прерывается: дедлайн 75 с, продлевается пока растут потоки или
  `rx`; бэкофф 5/15/30/60/120 с с джиттером.
- Капча: восстановление на паузе (ядро само продлевает дедлайн), решение — в приложении
  или по уведомлению.
- On-demand (`NEOnDemandRuleConnect`) включается вместе с VPN в приложении и Control Center
  и выключается перед явным stop. После jetsam, краша или перезагрузки VPN поднимается сам;
  остановка из Settings при включённом on-demand снова запустит туннель — выключайте VPN
  через приложение.
- Логи: одна строка `[RECOVERY] <phase>: <detail>` на смену фазы.

Ветка `fix/tunnel-recovery` использует ядро из ветки `fix/stream-recovery`
(`purkalolka/free-turn-proxy`): `MobileEnsureStreams`, `RestartStream`, `StreamsDetail`.
При сборке этой ветки передавайте `core_ref=fix/stream-recovery` (вход workflow); после
merge ядра в `main` верните `core_ref=main`.

## Долгий лог

Расширение дописывает `tunnel.log` в общий контейнер App Group. Новое подключение добавляет
разделитель сессии и больше не удаляет прежнюю историю; остановка VPN дожидается записи
очереди логирования. Экран показывает только последние 200 КБ, а кнопка **Export full log**
передаёт полный файл в системное меню «Поделиться». История удаляется только кнопкой **Clear**
или вместе с данными приложения. Для сохранения логов после остановки VPN подпись приложения
и расширения должна давать им доступ к одной App Group; в диагностике видно её состояние.
Если общего контейнера нет, приложение сохраняет полученные через канал строки у себя и
показывает **Export received log**. Эта копия содержит только время, пока приложение было
активно и получало сообщения; для полного фонового лога нужна общая App Group.

## Приватность логов

Всё, что пишется в `tunnel.log` и уходит в приложение по каналу, проходит через
`Shared/Redactor.swift`: share-ссылки `freeturn://`, ссылки VK, captcha URL, токены и
session id в query-параметрах и JSON-телах заменяются на `<redacted>`. В репозитории нет
ни реальных ссылок, ни логов устройств.

## Сборка unsigned IPA без GitHub Actions

Нужны macOS с полным Xcode и iOS SDK, Git и XcodeGen. Для ручной сборки
на Codemagic выберите workflow **FreeTurn unsigned IPA**, точную ветку обновления
и новый целочисленный `build_number`. Workflow не запускается по пушу,
не публикует релизы и не требует сертификатов подписи.

На macOS тот же процесс запускается командой:

```sh
bash scripts/build-unsigned-ipa.sh 40
```

Скрипт собирает содержимое текущего коммита (не локальные правки), сверяет
SHA-256 архива ядра из `core-release.lock` и проверяет arm64-бандлы приложения
и двух расширений. Артефакты: `build/ipa/FreeTurn-unsigned.ipa`,
файл SHA-256 и сведения о коммитах и версии Xcode.

Ядро `v5.1.0-p1` — это версия ядра из Android-релиза `v6.0.0-mvp.1`,
а не версия iOS-приложения. Для этого стека нужен совместимый сервер. Для VK
Calls приложение может запросить ручной вход в VK. WorkSpace использует только
разрешённое гостевое приглашение. Direct подключается к FreeTurn-серверу без
звонка, если режим явно задан в share-ссылке.
IPA **не подписан**: для установки и реальной проверки VPN на устройстве
нужны подпись и provisioning profiles с нужными entitlements.

### Import from a QR code (iOS)

On the main screen, tap **Scan QR code**, allow camera access, and aim at the
configuration. **Paste configuration** accepts the same text without the camera.
The app shows an import confirmation and does not start the VPN automatically.

- A `freeturn://` link imports the existing FreeTurn profile, including any
  embedded WireGuard/AmneziaWG configuration. When no invite is embedded, add
  the required VK Calls or VK WorkSpace invite separately.
- A supported VK Calls or VK WorkSpace HTTPS invite fills the call field; it
  does not replace the required FreeTurn share link.
- A plain WireGuard/AmneziaWG QR (`[Interface]` and `[Peer]`) selects direct
  WireGuard without TURN or VK. The pinned core requires numeric IP endpoints
  with ports, and this iOS build routes IPv4 only. Import profiles only from
  trusted sources. Plain profiles are stored in the app's Keychain for reuse.
