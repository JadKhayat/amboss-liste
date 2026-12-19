-- Export der Lernstände für die tägliche Sicherung als Datei (z. B. auf iCloud Drive)
-- Einmal im Supabase SQL Editor ausführen (nach supabase.sql). Kann gefahrlos mehrfach ausgeführt werden;
-- der Schlüssel bleibt dabei derselbe. Die letzte Zeile zeigt den geheimen Schlüssel an.
--
-- Abrufen (z. B. per curl):
--   POST https://<projekt>.supabase.co/rest/v1/rpc/export_lernstaende
--   Header apikey: <publishable key>, Content-Type: application/json
--   Body {"p_schluessel": "<geheimer Schlüssel>"}
-- Antwort: {"stand": ..., "nutzer": [{"name","pin_hash","fertig","oeffentlich","erstellt"}, ...]}
--
-- Zurückspielen einer Datei (im SQL Editor, Dateiinhalt zwischen die $$ einfügen):
--   select public.import_lernstaende($$ { ...Inhalt der Datei... } $$::json);
-- Vorhandene Nutzer bekommen den Stand aus der Datei, fehlende werden mit ihrer PIN neu angelegt.

alter table public.nutzer add column if not exists oeffentlich boolean not null default true;

create table if not exists public.export_schluessel (
  id         int primary key default 1 check (id = 1),
  schluessel text not null
);
alter table public.export_schluessel enable row level security;
revoke all on table public.export_schluessel from anon, authenticated;
insert into public.export_schluessel (schluessel)
values (encode(extensions.gen_random_bytes(24), 'hex'))
on conflict (id) do nothing;

create or replace function public.export_lernstaende(p_schluessel text)
returns json language plpgsql security definer set search_path = public as $$
begin
  if p_schluessel is null or p_schluessel is distinct from (select schluessel from public.export_schluessel where id = 1) then
    perform pg_sleep(1);
    raise exception 'Kein Zugriff';
  end if;
  return json_build_object(
    'stand', to_char(now() at time zone 'Europe/Berlin', 'YYYY-MM-DD HH24:MI:SS'),
    'nutzer', (select coalesce(json_agg(json_build_object(
                 'name', name, 'pin_hash', pin_hash, 'fertig', fertig,
                 'oeffentlich', oeffentlich, 'erstellt', erstellt) order by lower(name)), '[]'::json)
               from public.nutzer));
end $$;
revoke all on function public.export_lernstaende(text) from public, authenticated;
grant execute on function public.export_lernstaende(text) to anon;

create or replace function public.import_lernstaende(p_daten json)
returns text language plpgsql security definer set search_path = public as $$
declare n int := 0; r json;
begin
  for r in select * from json_array_elements(p_daten->'nutzer') loop
    insert into public.nutzer (name, pin_hash, fertig, oeffentlich, erstellt)
    values (r->>'name', r->>'pin_hash',
            array(select json_array_elements_text(coalesce(r->'fertig', '[]'::json))),
            coalesce((r->>'oeffentlich')::boolean, true),
            coalesce((r->>'erstellt')::timestamptz, now()))
    on conflict (name) do update
      set fertig = excluded.fertig, oeffentlich = excluded.oeffentlich;
    n := n + 1;
  end loop;
  return 'Zurückgespielt: ' || n || ' Nutzer aus der Sicherung vom ' || coalesce(p_daten->>'stand', '?') || '. Bitte die Webseite neu laden lassen.';
end $$;
revoke all on function public.import_lernstaende(json) from public, anon, authenticated;

-- Den geheimen Schlüssel anzeigen (für die Einrichtung der täglichen Sicherung):
select schluessel from public.export_schluessel;
