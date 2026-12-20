-- Выполняется один раз при первом запуске контейнера (пустой том pgdata).
-- Библиотека уже загружена через shared_preload_libraries в docker-compose.yml,
-- здесь создаётся само расширение в базе kiva.
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
