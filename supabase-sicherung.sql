-- Sicherung der Lernstände: Verlauf jeder Änderung + Wiederherstellen
-- Einmal im Supabase SQL Editor ausführen. Kann gefahrlos mehrfach ausgeführt werden.
--
-- Ab dann legt die Datenbank vor jeder Änderung an einem Nutzer (Haken, Ausblenden, Einstellungen,
-- Sichtbarkeit, PIN) und vor jedem Löschen den alten Stand in public.nutzer_verlauf ab.
-- Aufbewahrt wird alles der letzten 90 Tage, mindestens aber die letzten 50 Stände je Nutzer.
-- Die Tabelle ist von außen nicht erreichbar; Ansehen und Wiederherstellen nur hier im SQL Editor.
--
-- BENUTZEN (im SQL Editor):
--   select * from public.sicherungen();                 -- letzte Änderungen aller Nutzer
--   select * from public.sicherungen('Lea');            -- nur Lea
--   select public.wiederherstellen('Lea', '2026-12-18 18:00');   -- Lea auf den Stand von dann (Uhrzeit = deutsche Zeit)
--   select public.sicherung_jetzt();                     -- jetzigen Stand aller Nutzer als Sicherungspunkt ablegen
-- Danach Lea die Webseite neu laden lassen. Das Wiederherstellen landet selbst im Verlauf, lässt sich also rückgängig machen.

alter table public.nutzer add column if not exists oeffentlich boolean not null default true;

create table if not exists public.nutzer_verlauf (
  id         bigserial primary key,
  name       text not null,
  geaendert  timestamptz not null default now(),
  aktion     text not null,          -- 'update' oder 'delete'
  alt        jsonb not null          -- der Stand VOR der Änderung
);
create index if not exists nutzer_verlauf_name_zeit on public.nutzer_verlauf (name, geaendert);
alter table public.nutzer_verlauf enable row level security;
revoke all on table public.nutzer_verlauf from anon, authenticated;

-- Vor jeder echten Änderung den alten Stand merken (Fehlversuche/Sperre zählen nicht)
create or replace function public._nutzer_verlauf_merken()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE'
     and new.fertig      is not distinct from old.fertig
     and new.oeffentlich is not distinct from old.oeffentlich
     and new.pin_hash    is not distinct from old.pin_hash then
    return new;
  end if;
  insert into public.nutzer_verlauf (name, aktion, alt)
  values (old.name, lower(tg_op), to_jsonb(old) - 'fehlversuche' - 'gesperrt_bis');
  -- Aufräumen: älter als 90 Tage weg, aber die letzten 50 Stände je Nutzer immer behalten
  delete from public.nutzer_verlauf v
   where v.name = old.name
     and v.geaendert < now() - interval '90 days'
     and v.id not in (select id from public.nutzer_verlauf where name = old.name order by geaendert desc limit 50);
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;
revoke all on function public._nutzer_verlauf_merken() from public, anon, authenticated;

drop trigger if exists nutzer_verlauf on public.nutzer;
create trigger nutzer_verlauf
  before update or delete on public.nutzer
  for each row execute function public._nutzer_verlauf_merken();

-- Übersicht: welche Stände gibt es? (Uhrzeit in deutscher Zeit; "haken" ohne Ausgeblendetes/Einstellungen)
create or replace function public.sicherungen(p_name text default null)
returns table (name text, stand_bis text, haken int, ausgeblendet int, aktion text)
language sql security definer set search_path = public as $$
  select v.name,
         to_char(v.geaendert at time zone 'Europe/Berlin', 'DD.MM.YYYY HH24:MI:SS'),
         (select count(*)::int from jsonb_array_elements_text(coalesce(v.alt->'fertig','[]'::jsonb)) t where t !~ '^[a-z]:'),
         (select count(*)::int from jsonb_array_elements_text(coalesce(v.alt->'fertig','[]'::jsonb)) t where t like 'x:%'),
         case v.aktion when 'delete' then 'gelöscht' when 'sicherung' then 'Sicherung' else 'geändert' end
    from public.nutzer_verlauf v
   where p_name is null or v.name = p_name
   order by v.geaendert desc
   limit 300;
$$;
revoke all on function public.sicherungen(text) from public, anon, authenticated;

-- Wiederherstellen: Nutzer auf den Stand zum Zeitpunkt p_zeitpunkt (deutsche Zeit) setzen.
-- Haken, Ausgeblendetes, Einstellungen und Sichtbarkeit; die PIN bleibt, wie sie jetzt ist.
-- Wurde der Nutzer gelöscht, wird er mit seinem damaligen Stand und seiner damaligen PIN neu angelegt
-- (liegt der Zeitpunkt nach dem Löschen, mit dem letzten Stand vor dem Löschen).
create or replace function public.wiederherstellen(p_name text, p_zeitpunkt timestamp)
returns text language plpgsql security definer set search_path = public as $$
declare
  v public.nutzer_verlauf;
  z timestamptz := p_zeitpunkt at time zone 'Europe/Berlin';
  f text[];
begin
  -- Der Stand zum Zeitpunkt z steckt in der ersten Änderung NACH z (dort ist der alte Stand gemerkt)
  select * into v from public.nutzer_verlauf
   where name = p_name and geaendert > z
   order by geaendert asc limit 1;
  if not found then
    if exists (select 1 from public.nutzer where name = p_name) then
      return 'Seit diesem Zeitpunkt hat sich bei ' || p_name || ' nichts geändert. Nichts zu tun.';
    end if;
    -- gelöscht, aber Zeitpunkt nach dem Löschen: den letzten bekannten Stand nehmen
    select * into v from public.nutzer_verlauf where name = p_name order by geaendert desc limit 1;
    if not found then return 'Zu ' || p_name || ' gibt es keine Sicherung.'; end if;
  end if;
  f := array(select jsonb_array_elements_text(coalesce(v.alt->'fertig','[]'::jsonb)));
  if exists (select 1 from public.nutzer where name = p_name) then
    update public.nutzer
       set fertig = f, oeffentlich = coalesce((v.alt->>'oeffentlich')::boolean, true)
     where name = p_name;
  else
    insert into public.nutzer (name, pin_hash, fertig, oeffentlich, erstellt)
    values (p_name, v.alt->>'pin_hash', f, coalesce((v.alt->>'oeffentlich')::boolean, true),
            coalesce((v.alt->>'erstellt')::timestamptz, now()));
  end if;
  return 'Wiederhergestellt: ' || p_name || ' auf den Stand vom '
      || to_char(p_zeitpunkt, 'DD.MM.YYYY HH24:MI') || ' ('
      || (select count(*) from unnest(f) t where t !~ '^[a-z]:') || ' Haken). Bitte die Webseite neu laden lassen.';
end $$;
revoke all on function public.wiederherstellen(text, timestamp) from public, anon, authenticated;

-- Sicherungspunkt: den jetzigen Stand aller Nutzer ablegen (ändert nichts an den Nutzern).
-- Passt zum Wiederherstellen: Ein Zeitpunkt kurz vor der Sicherung liefert genau diesen Stand.
create or replace function public.sicherung_jetzt()
returns text language plpgsql security definer set search_path = public as $$
declare n int;
begin
  insert into public.nutzer_verlauf (name, aktion, alt)
  select name, 'sicherung', to_jsonb(u) - 'fehlversuche' - 'gesperrt_bis' from public.nutzer u;
  get diagnostics n = row_count;
  return 'Gesichert: ' || n || ' Nutzer, Stand ' || to_char(now() at time zone 'Europe/Berlin', 'DD.MM.YYYY HH24:MI:SS') || '.';
end $$;
revoke all on function public.sicherung_jetzt() from public, anon, authenticated;
