-- Chess Duo owner tables (live on Berth app chessduo).
-- Created via: berth tables create ... --read owner --write owner [--updated-at]
--
-- profiles (owner_id unique via upsert on owner_id)
--   display_name text
--   settings jsonb   Stamped<SyncedSettings>
--   stats jsonb      Stamped<PlayerStats>
--   active_room jsonb Stamped<OnlineSessionInfo>
--   recent_rooms jsonb { codes: string[] }
--
-- game_records (upsert on id)
--   id uuid (client game id)
--   mode text
--   started_at, ended_at timestamptz
--   is_finished boolean
--   data jsonb (GameRecord)
--   deleted_at timestamptz (tombstone)
--   updated_at timestamptz (row sync cursor)

alter table profiles
  add constraint profiles_owner_one unique (owner_id);;

create index if not exists game_records_owner_updated on game_records (owner_id, updated_at asc);;

-- games.creator_color text null: 'white' | 'black' | 'random', sent by apps from 2.3 on (2026-12-22).
-- Null means an older app, which cannot follow a color swap, so its creator always plays White.

-- 2.3 game state. Apply before deploying game.ts. Historical archives have no known round.
alter table games add column if not exists round integer not null default 1;
alter table games add column if not exists end_reason text;
alter table match_archives add column if not exists round integer;
alter table push_tokens add column if not exists language text;

-- A finish and a rematch can both pass the archive lookup before either inserts.
create unique index if not exists match_archives_game_round
  on match_archives (game_id, round) where round is not null;
