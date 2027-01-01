# План рефакторинга `AppState`

Дата: 2027-01-01
Статус: завершён

## Цель
Снизить связность и риск регрессий в `MultumChat/App/AppState.swift` (4 730 строк) и его расширениях (`AppState+*.swift`, 1 155 строк) поэтапно, без массовой переписки.

## Этап 1 — Критические исправления корректности (выполнено, коммит `d89b33c`)
1. **Сериализация `enqueueNativePersistence` (`AppState.swift`)**
   - Сейчас ссылка `pendingNativePersistence` перезаписывается при каждом новом вызове, из-за чего `await pendingNativePersistence?.value` не ждёт более ранние незавершённые записи.
   - Решение: связывать каждую новую задачу с предыдущей (`await previous?.value`), гарантируя строгий FIFO-порядок и полное ожидание очереди.
2. **Сохранение `notificationsEnabled` при переключении активности аккаунта (`AppState+Accounts.swift`)**
   - Сейчас `setAccountActive` безусловно ставит `updated.notificationsEnabled = true`.
   - Решение: убрать принудительный сброс, сохраняя пользовательскую настройку уведомлений.
3. **Инвалидация кэша избранных чатов (`AppState+Favorites.swift`)**
   - Сейчас кэш `cachedFavoriteConversations` проверяет только `currentKeys == cachedFavoriteKeys && conversations.count == cachedConversationsSnapshotCount`, поэтому при обновлении чатов без изменения их количества может вернуть устаревшие данные (например, старый `unreadCount` или `lastMessagePreview`).
   - Решение: вычислять актуальный список из `conversations` по ключам или инвалидировать кэш по версии/изменению данных.
4. **Единые правила фильтрации сайдбара и поиска (`AppState+Search.swift`, `AppState.swift`)**
   - Сейчас `computeSidebarSearch` не учитывает `isActive` аккаунтов при фильтрации результатов поиска.
   - Решение: передавать множество активных `accountID` в `computeSidebarSearch` и исключать чаты неактивных аккаунтов аналогично обычному списку сайдбара.

## Этап 2 — Декомпозиция (последующие итерации)
5. **Отправка и автопересылка**:
   - [x] `forward(...)` возвращает `Set<UUID>` доставленных/отправленных получателей; автопересылка пишет в `forward_logs` только если `delivered.contains(recipient.id)`.
   - [x] Привязать `AutoForwardRule` к `fromAccountID`/`toAccountID` с обратной совместимой миграцией колонок `auto_forward_rules` в SQLite и изоляцией мультиаккаунтов в `AppState+AutoForward.swift`.
6. **Координатор аккаунтов и синхронизации**:
   - [x] Вынесены жизненный цикл подключений, синхронизация аккаунтов, буферизация и очередь записи входящих native-событий (`wireNativeProtocolCallbacks`, `persistNativeConversation`, `persistNativeMessages`, `enqueueNativePersistence`, `syncProviderAccount`, `syncWebAccount`, `startLiveReceiverIfNeeded`) в `MultumChat/App/AppState+Sync.swift` (`AppState.swift`: 4 757 → 3 845 строк).
   - [x] Переданы обработчики звонков из `wireNativeProtocolCallbacks` и методы управления звонками в `MultumChat/App/AppState+Calls.swift`.
7. **Состояние UI**:
   - [x] Выровнять фильтрацию `joinedGroups` по `activeAccountIDs` в обычном сайдбаре и поиске (`AppState.swift`, `AppState+Search.swift`).
   - [x] Вынесена логика сайдбара (`rebuildSidebarConversations`, `rebuildSidebarConversationsSync`, `subchats`, `loadSubchats`, `archivedUnreadCount`) в `MultumChat/App/AppState+Sidebar.swift`.
   - [x] Вынесены отправка сообщений, вложений и пересылка (`sendMessage`, `sendAttachments`, `sendAttachment`, `forward`, `stageForwardDraft`, `performTextSend`, `performAttachmentSend`, `stageOutgoingMessage`, `schedulePostSendSync`, `finalizeOutgoingMessage`, `markOutgoingFailed`) в `MultumChat/App/AppState+Sending.swift` (`AppState.swift`: 3 458 → 2 458 строк).
   - [x] Выделить состояние открытого чата: оптимистичные мутации и редактирование/удаление вынесены в `MultumChat/App/AppState+Mutations.swift`, загрузка истории и пагинация — в `MultumChat/App/AppState+History.swift`.
   - [x] Вынести модуль перевода и HTML-обработчик из `AppState+Translation.swift` (вынесены типы в `TranslationSupport.swift` и SwiftUI-представления в `Views/Translation/ChatTranslationViews.swift`).
   - [x] Вынесены вложения, предзагрузка и кэш в `MultumChat/App/AppState+Media.swift`, обработка кнопок/меню ботов — в `MultumChat/App/AppState+Bots.swift`.
   - [x] Оставить в `AppState` только сборку компонентов, свойства состояния и общую навигацию.

## Критерии приёмки Этапа 1
- `enqueueNativePersistence` выполняет задачи строго последовательно и корректно ожидает всю очередь.
- `setAccountActive` не сбрасывает `notificationsEnabled`.
- `favoriteConversations` не возвращает устаревшие объекты при изменении `conversations` без изменения `count`.
- `computeSidebarSearch` исключает неактивные аккаунты.
- Сборка/тесты проходят (`pnpm run test:sandbox` или `pnpm run build:ios` — в зависимости от ограничений окружения), финальный diff проверен через Codex CLI.
