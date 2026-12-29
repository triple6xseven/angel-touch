# Angel Touch · Privacy / Конфиденциальность

[English](#english) · [Русский](#русский)

## English

Angel Touch edits files on your device. You can work offline with downloaded media. This version has no account, ads or analytics SDK. It does not send your projects or media to the developer.

### What you choose

- **Import and save.** Pick items in Photos or Files. A cloud provider may need a connection to download them. Saving a new copy requests add-only access. Optional recent-screenshot selection and reversible editing in Photos need read/write access. Choosing a file or using the system Photos picker is not blanket library access. You can also save to Files.
- **Analysis.** Subject cutouts, screen text recognition and highlights run locally. Automatic captions request Speech Recognition permission and use the selected recording. If on-device recognition is unavailable for your language, the app stops. You can change Photos and Speech Recognition permissions in Settings.
- **Sharing and updates.** You choose which exports to share and where to send them. The destination app or service handles its copy under its own policy. **Check updates** opens GitHub and needs an internet connection.

### What stays on your device

- **Projects** keep copies of imported files, names, edits and applied captions. Duplicate projects share the same source files. Removing a clip leaves its source in app storage. Photo studio edits are temporary. Save the result or add it to a timeline before closing.
- **Analysis cache.** To speed up repeat scans, the app stores audio levels, motion measurements, timing and file metadata. This cache excludes raw frames, audio and transcripts. Clearing it in **Privacy** removes both the disk index and the in-session audio/motion and motion-only measurements, keeping your drafts and media. A scan already underway may finish review but cannot refill the cleared cache; a new scan can rebuild it.
- **Backups.** Depending on your settings, [iCloud Backup](https://support.apple.com/en-us/108770) may include projects and imported files. Photos and Files can also sync exports.
- **Removal.** Export anything you want to keep before using [Delete App](https://support.apple.com/en-us/102598) in device storage settings. This removes local drafts and imported copies. Offloading keeps them. Manage saved exports and backups separately.

A portable project backup contains the original media and editable timeline. Angel Touch does not encrypt that archive. Treat it as sensitive and share it only with intended recipients.

For general questions, use [GitHub Issues](https://github.com/triple6xseven/angel-touch/issues). Posts are public. Please leave out personal details, screenshots and media.

## Русский

Angel Touch обрабатывает файлы на устройстве. С уже скачанными материалами можно работать без интернета. В этой версии нет учётных записей, рекламы и сторонних модулей аналитики. Приложение не отправляет ваши проекты и медиафайлы разработчику.

### Что выбираете вы

- **Импорт и сохранение.** Вы выбираете материалы в «Фото» или «Файлах». Для загрузки из облака может понадобиться интернет. Для сохранения новой копии нужен доступ только на добавление. Дополнительные функции выбора недавних скриншотов и обратимой правки в «Фото» запрашивают доступ на чтение и запись. Выбор в системном окне сам по себе не открывает приложению всю медиатеку. Можно сохранить результат и в «Файлы».
- **Анализ.** Приложение выделяет объекты, распознаёт текст на экране и ищет интересные моменты на устройстве. Для автоматических субтитров нужен доступ к распознаванию речи в выбранной записи. Если система не поддерживает локальное распознавание для вашего языка, обработка остановится. Разрешения для «Фото» и распознавания речи можно изменить в настройках устройства.
- **Отправка и обновления.** Вы выбираете, какой файл отправить и куда. Получатель хранит и обрабатывает копию по своим правилам. Кнопка «Проверить обновления» открывает GitHub. Для этого нужен интернет.

### Что хранится на устройстве

- **Проекты** содержат копии импортированных файлов, названия, правки и применённые субтитры. Копии проекта используют общие исходники. При удалении клипа с таймлайна исходный файл остаётся в приложении. Правки в фотостудии временные. Перед закрытием сохраните результат или добавьте его на таймлайн.
- **Кэш анализа.** Чтобы ускорить повторный поиск моментов, приложение сохраняет уровни звука, показатели движения, временные отметки и сведения о файлах. В кэше нет исходных кадров, аудиозаписей и расшифровок речи. Очистка кэша в разделе «Конфиденциальность» удаляет индекс на диске и временные измерения звука и движения в памяти, не затрагивая черновики и исходники. Уже запущенный анализ может завершиться, но не заполнит очищенный кэш; новый анализ может создать его заново.
- **Резервные копии.** В зависимости от настроек проекты и импортированные файлы могут попасть в [резервную копию iCloud](https://support.apple.com/ru-ru/108770). «Фото» и «Файлы» также могут синхронизировать результаты с облаком.
- **Удаление.** Сначала экспортируйте нужные материалы. Команда [«Удалить приложение»](https://support.apple.com/ru-ru/102598) в настройках хранилища удаляет локальные черновики и импортированные копии. При сгрузке приложения они сохраняются. Экспортированные файлы и резервные копии нужно удалять отдельно.

Переносимая резервная копия проекта содержит исходные файлы и таймлайн. Angel Touch не шифрует этот архив. Передавайте его только предполагаемым получателям.

Общие вопросы можно задать в [GitHub Issues](https://github.com/triple6xseven/angel-touch/issues). Сообщения видны всем. Пожалуйста, не публикуйте личные данные, снимки экрана и медиафайлы.
