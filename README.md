# Trade bot — сигналы в Telegram 24/7 (GitHub Actions)

Бот проверяет 24 пары Bybit/Binance и присылает сигналы в Telegram. Работает в облаке GitHub Actions по расписанию каждые 5 минут — компьютер включать не нужно.

## Что внутри
- `bot.ps1` — сам бот (Bybit + Binance с фолбэком, фьючерсы 15m и бинарные 5m).
- `.github/workflows/signals.yml` — расписание и запуск в облаке.
- `state.json`, `signals-*.csv` — состояние и журнал (обновляются ботом в репозитории).

## Первичная настройка (один раз)
1. Создай на GitHub пустой **приватный** репозиторий, например `trade-bot` (без README).
2. В репозитории: **Settings → Secrets and variables → Actions → New repository secret**, добавь два секрета:
   - `TELEGRAM_TOKEN` — токен бота от @BotFather;
   - `TELEGRAM_CHAT_ID` — твой chat id (число из `telegram.json`, поле `ChatId`).
3. Залей файлы в репозиторий (ветка `main`).
4. Открой вкладку **Actions** → workflow «Trade bot signals» → **Enable workflow** (если попросит) → **Run workflow** для проверки.
5. Напиши боту в Telegram любое сообщение (если ещё не писал) — иначе он не сможет тебе отвечать.

> Если GitHub не разрешает пуш из Actions: **Settings → Actions → General → Workflow permissions → Read and write permissions**.

## Проверка
- В **Actions** должен появиться успешный запуск «Trade bot signals».
- В `state.json` появятся последние отправленные сигналы, в `signals-*.csv` — журнал.
- В Telegram придёт сообщение `... фьючерс: LONG/SHORT` или `.../USD (реальный график): ВВЕРХ/ВНИЗ`.

## Ограничения
- Расписание GitHub Actions может задерживаться на 1–5 минут (иногда больше при нагрузке).
- Бесплатные минуты: приватный репозиторий тратит минуты GitHub Actions; публичный — бесплатно. Один запуск ~1 минута.
- Бот только присылает сигналы, сделки не открывает. Прошлый результат не гарантирует будущий.
- Токены хранятся только в секретах GitHub, в репозиторий не попадают (`telegram.json` в `.gitignore`).

## Локальный запуск (как раньше)
`start.bat` в папке бота на компьютере.
