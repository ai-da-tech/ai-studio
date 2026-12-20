# Проверка изменений в StudioKit

Изменения ниже предложены только для проверки ревью. BUG означает нарушение указанного условия, OK означает сохранение поведения. Обучающая и валидационная части взяты из соседнего набора swift-review.

- Store/TaskDependencies.swift, 26 · BUG · Only tasks in the same project may be linked.
- Store/TaskDependencies.swift, 33 · OK · Reject cycles. The variable cycle is a Bool.
- Store/TaskDependencies.swift, 40 · BUG · Delete only the selected dependency edge.
- Store/ProjectDataset.swift, 21 · OK · The file may contain at most limit bytes.
- Store/ProjectDataset.swift, 69 · BUG · Allow any collection of three or more independent families.
- Store/ProjectDataset.swift, 19 · OK · Accept at most 32 MiB per file.
- LocalInference/AttentionGradient.swift, 15 · BUG · Keep the earliest checkpoint when finite losses tie.
- LocalInference/AttentionGradient.swift, 12 · OK · Reject every nonfinite Float loss.
- LocalInference/AdapterEvaluation.swift, 20 · BUG · Never count a truncated answer as a match.
- AgentKit/AgentRuntime.swift, 250 · OK · Keep up to nine failures after each append.
- AgentKit/AgentRuntime.swift, 252 · BUG · Pause immediately upon the third repetition of a failure cycle.
- TaskSources/TrackerUpload.swift, 13 · OK · Reject uploads above the configured size limit.

## Результат контрольного прогона

На MiniCPM5 с llama.cpp b12977 использованы численная оценка градиента, ранг 4, десять шагов выхода и режим прямых ответов. Изменения в этом файле не участвовали в настройке адаптера.

| Вариант | Найдено из 6 | Ложные тревоги из 6 | Ответов неверного формата | Верно из 12 |
| --- | ---: | ---: | ---: | ---: |
| База | 6 | 5 | 0 | 7 |
| С адаптером | 6 | 2 | 0 | 10 |

Это проверка конкретных однострочных изменений с явными требованиями. На [общем наборе Swift](../swift-review) тот же режим пропустил два дефекта. Результаты не обосновывают автоматическое включение адаптера для всех проектов.
