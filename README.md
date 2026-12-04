# CSQTT iOS

Клиент для iOS, который строит туннель до сервера через TURN relay. Приложение разработано
в исследовательских и образовательных целях и не является средством обхода закона.

Общая часть всех режимов — работа через [TURN relay](https://www.rfc-editor.org/info/rfc8656/):
клиент получает пару `username`/`password`, поднимает несколько TURN-аллокаций и несёт в них
свой трафик. Промежуточное звено позволяет работать там, где прямой UDP закрыт: в корпоративной
сети, у сотового оператора, в гостевом Wi-Fi.

Приложение состоит из трёх частей:

| Часть | Что это |
|---|---|
| `VKTurnProxy/` | Swift-приложение (SwiftUI) и расширение `PacketTunnel` (`NEPacketTunnelProvider`) |
| `WireGuardBridge/` | Go-мост, собранный как `WireGuardTURN.xcframework` (cgo), — движок туннеля внутри расширения |
| `pkg/` | Go-ядро: TURN-клиент, пул кредов, протоколы `csqtt` и обвязка транспортов |

## Режимы транспорта

Режим задаётся в карточке сервера и определяет, как именно трафик упаковывается в TURN:

| Режим | Что внутри |
|---|---|
| Legacy (DTLS+WG) | DTLS к серверу, внутри WireGuard |
| SRTP | SRTP поверх TURN без WireGuard-обвязки |
| SRTP+WRAP | SRTP с обфускацией WRAP |
| SRTP-WRAP-A | WRAP-A, ключи WireGuard выдаёт сервер (`GETCONF`) |
| SRTP-WRAP-S | WRAP-S с профилем обфускации `rtpopus`/`rtpopus2`/`rtpopus3` |
| csqtt 2.1.9 | RTP-фрейминг ChaCha20-Poly1305, идентичность устройства на пароле |
| csqtt 2.5 | Без устройств: адрес туннеля принадлежит паролю, ключи из DTLS |

`csqtt` не имеет forward secrecy: пароль — единственный ключ туннеля, и записанный сегодня
трафик можно расшифровать, узнав пароль позже. Остальные режимы этим свойством не обладают.

## Откуда берутся TURN-креды

Два источника, переключаются тумблером **TURNPLUS credentials** на главном экране:

1. **Свои данные** — VK-ссылка на звонок (`https://vk.ru/call/join/…`), вход в аккаунт VK
   либо ссылки на звонки Одноклассников. Креды добывает Go-пул по мере надобности.
2. **Подписка TURNPLUS** — готовый набор пар, общий на все серверы подписки. Подписка одна
   на приложение; она приносит адрес сервиса кредов и токен, токен хранится в Keychain.
   Набор кладётся в `creds-pool.json` и в `creds-pool-csqtt.json` (у `csqtt` свой пул), откуда
   его читает расширение при старте.

Обновление набора: при входе в приложение, если до истечения осталось меньше 30 минут;
на Connect — та же проверка; кнопкой в карточке подписки — по требованию. Пока приложение
закрыто, креды не обновляются: фонового цикла на iOS нет, расширение живёт только с поднятым
туннелем.

## Сборка

Нужны macOS, Xcode и Go (версия — из `go.mod`).

```bash
# 1. Go-мост как xcframework (arm64 устройство + arm64 симулятор)
make -C WireGuardBridge xcframework

# 2. Приложение без подписи
xcodebuild \
  -project VKTurnProxy/VKTurnProxy.xcodeproj \
  -scheme VKTurnProxy \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

CI собирает то же самое и публикует `VKTurnProxy-unsigned.ipa` как артефакт:

- `.github/workflows/ios-unsigned.yml` — сборка IPA на каждый push в `main`;
- `.github/workflows/vk-turn-proxy-console.yml` — консольные бинарники.

## Установка

Готовый `.ipa` из артефактов CI **не подписан**. Подписать его нужно своим сертификатом
(AltStore, Sideloadly, Esign или профиль Xcode). Требование Apple: приложение с
`NEPacketTunnelProvider` работает только с сертификатом, у которого включена возможность
Network Extension, — сертификат бесплатного аккаунта для VPN не подходит.

Часть данных (логи расширения, Keychain) привязана к entitlements подписи: при смене
сертификата или переподписи сторонним профилем доступ к ним может пропасть — приложение
скажет об этом текстом ошибки, а не молча.

## Настройка сервера

Сервер — отдельный проект (`rust-server`). Секреты в репозиторий не попадают: приложение
не содержит ссылок на подписку, а сервер принимает их файлом:

```bash
rust-server --sub-file /path/to/subscription.txt
```

## Структура репозитория

```
VKTurnProxy/            Swift-приложение и расширение-туннель
WireGuardBridge/        Go-мост (cgo), точка входа движка
pkg/                    Go-ядро: TURN, пул кредов, csqtt
tools/                  консольные утилиты и проверки
docs/                   документация (setup.md, console.md)
.github/workflows/      CI: unsigned IPA и консольные сборки
```

## Документация

- [Как это работает, режимы, настройки, Backup/Restore, капча, FAQ](docs/setup.md)
- [Консольный клиент](docs/console.md)

## Credits

Based on [vk-turn-proxy](https://github.com/cacggghp/vk-turn-proxy) by
[cacggghp](https://github.com/cacggghp) and its iOS port
[vk-turn-proxy-ios](https://github.com/anton48/vk-turn-proxy-ios).

## License

[GNU General Public License v3.0](LICENSE) (GPL-3.0) — as a derivative of
[vk-turn-proxy](https://github.com/cacggghp/vk-turn-proxy) (GPL-3.0).

Files that carry an `SPDX-License-Identifier` header are additionally available under the
license named there (e.g. MIT); the project as a whole is GPL-3.0.
