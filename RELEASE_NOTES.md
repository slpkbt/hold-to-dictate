# Hold to Dictate 0.3.0

Добавлена полная поддержка движка **Antigravity** для Windows и macOS.

- Выберите **Antigravity** в настройках Windows (**Settings… → Recognition engine**) или укажите `"engine": "antigravity"` в `settings.json` на macOS.
- Приложение использует текущую локальную сессию Antigravity (Windows Credential Manager / macOS Keychain или файловое хранилище `~/.gemini/jetski-standalone-oauth-token`) и передаёт 16 кГц PCM-поток напрямую в `aicode.googleapis.com` по протоколу потокового распознавания Antigravity с автоматическим определением языка и показом промежуточного текста в реальном времени.
- Сохранены все прежние режимы: локальное распознавание (Apple Speech / Windows Speech) и Codex.

Архивы для macOS (Apple Silicon + Intel) и Windows (x64 и ARM64) с контрольными суммами SHA-256 приложены ниже. Подробности настройки — в README.
