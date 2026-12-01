-- Forward migration:
-- 1. Add smartwatch / wearable telemetry columns to public.aktivitas and public.rute_points:
--    avg_hr_bpm, max_hr_bpm, source, source_app, external_id, and route point hr_bpm.
-- 2. Add partial unique index on (user_id, source, external_id) for idempotent Health Connect imports.

begin;

-- ---------------------------------------------------------------------------
-- 1. public.aktivitas wearable source, dedup key, and heart-rate columns
-- ---------------------------------------------------------------------------
alter table public.aktivitas
  add column if not exists avg_hr_bpm integer;

alter table public.aktivitas
  add column if not exists max_hr_bpm integer;

alter table public.aktivitas
  add column if not exists source text not null default 'pacer';

alter table public.aktivitas
  add column if not exists source_app text;

alter table public.aktivitas
  add column if not exists external_id text;

do $$
begin
  alter table public.aktivitas
    add constraint aktivitas_avg_hr_bpm_check
    check (avg_hr_bpm is null or (avg_hr_bpm >= 30 and avg_hr_bpm <= 240));
exception when duplicate_object then
  null;
end $$;

do $$
begin
  alter table public.aktivitas
    add constraint aktivitas_max_hr_bpm_check
    check (max_hr_bpm is null or (max_hr_bpm >= 30 and max_hr_bpm <= 240));
exception when duplicate_object then
  null;
end $$;

do $$
begin
  alter table public.aktivitas
    add constraint aktivitas_source_check
    check (source in ('pacer', 'health_connect', 'apple_health', 'ble_sensor', 'wear_os'));
exception when duplicate_object then
  null;
end $$;

create unique index if not exists aktivitas_user_source_external_idx
  on public.aktivitas (user_id, source, external_id)
  where external_id is not null;

-- ---------------------------------------------------------------------------
-- 2. public.rute_points per-point heart rate
-- ---------------------------------------------------------------------------
alter table public.rute_points
  add column if not exists hr_bpm integer;

do $$
begin
  alter table public.rute_points
    add constraint rute_points_hr_bpm_check
    check (hr_bpm is null or (hr_bpm >= 30 and hr_bpm <= 240));
exception when duplicate_object then
  null;
end $$;

commit;
