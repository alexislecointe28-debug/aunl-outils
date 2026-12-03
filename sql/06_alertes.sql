-- Alertes WhatsApp (via CallMeBot) : retards de retour et signalements matériel
-- Chaque destinataire active CallMeBot sur son téléphone et reçoit une clé personnelle
-- (https://www.callmebot.com/blog/free-api-whatsapp-messages/), saisie dans Réglages du site de pilotage.

create extension if not exists pg_net;
create extension if not exists pg_cron;

insert into public.parametres (cle, valeur) values
  ('whatsapp_securite_cle', 'null'),
  ('whatsapp_materiel_cle', 'null')
on conflict (cle) do nothing;

create table if not exists public.alertes (
  id uuid primary key default gen_random_uuid(),
  type text not null check (type in ('securite','materiel','test')),
  destinataire text,
  texte text not null,
  cree_le timestamptz not null default now(),
  requete_id bigint,
  statut text not null default 'en_attente' check (statut in ('en_attente','envoyee','sans_destinataire','erreur'))
);
alter table public.alertes enable row level security;

-- Envoi d'une alerte vers le destinataire du type donné ('securite' ou 'materiel')
create or replace function public._alerte(p_type text, p_texte text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare v_tel text; v_cle text; v_req bigint; v_id uuid;
begin
  v_tel := nullif(_param('whatsapp_' || p_type) #>> '{}', '');
  v_cle := nullif(_param('whatsapp_' || p_type || '_cle') #>> '{}', '');
  if v_tel is null or v_cle is null then
    insert into alertes (type, destinataire, texte, statut) values (p_type, v_tel, p_texte, 'sans_destinataire') returning id into v_id;
    return v_id;
  end if;
  v_req := net.http_get(
    url := 'https://api.callmebot.com/whatsapp.php',
    params := jsonb_build_object('phone', replace(v_tel, ' ', ''), 'text', p_texte, 'apikey', v_cle),
    timeout_milliseconds := 20000);
  insert into alertes (type, destinataire, texte, requete_id, statut) values (p_type, v_tel, p_texte, v_req, 'envoyee') returning id into v_id;
  return v_id;
exception when others then
  insert into alertes (type, destinataire, texte, statut) values (p_type, v_tel, p_texte || ' [' || sqlerrm || ']', 'erreur') returning id into v_id;
  return v_id;
end $$;

-- Signalement matériel → alerte
create or replace function public._signalement_alerte() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_nom text; v_type text;
begin
  select nom, type into v_nom, v_type from bateaux where id = new.bateau_id;
  perform _alerte('materiel',
    case when new.bloquant then '⛔ AUNL · ' || v_nom || ' (' || v_type || ') BLOQUÉ' else '🔧 AUNL · Signalement sur ' || v_nom || ' (' || v_type || ')' end
    || E'\n' || new.description
    || E'\n' || coalesce('par ' || new.cree_par, case when new.sortie_id is not null then 'au retour de sortie' else 'depuis la tablette' end)
    || ' · ' || to_char(new.cree_le at time zone 'Europe/Paris', 'DD/MM HH24:MI'));
  return new;
end $$;

drop trigger if exists signalement_alerte on public.signalements;
create trigger signalement_alerte after insert on public.signalements
  for each row execute function public._signalement_alerte();

-- Retards de retour → alerte (appelée toutes les 5 minutes)
create or replace function public._verifier_retards() returns int
language plpgsql security definer set search_path = public as $$
declare s record; n int := 0; v_delai int;
begin
  v_delai := coalesce((_param('alerte_retard_min') #>> '{}')::int, 30);
  for s in
    select so.id, so.depart, so.retour_prevu, b.nom, b.type,
      (select string_agg(m.prenom || ' ' || m.nom, ', ' order by sr.place) from sortie_rameurs sr join rameurs m on m.id = sr.rameur_id where sr.sortie_id = so.id) equipage
    from sorties so join bateaux b on b.id = so.bateau_id
    where so.retour is null and so.alerte_envoyee_le is null
      and so.retour_prevu + make_interval(mins => v_delai) < now()
      and so.depart > now() - interval '24 hours'
  loop
    perform _alerte('securite',
      '🚨 AUNL · ' || s.nom || ' (' || s.type || ') pas encore rentré'
      || E'\nParti à ' || to_char(s.depart at time zone 'Europe/Paris', 'HH24:MI')
      || ', retour prévu à ' || to_char(s.retour_prevu at time zone 'Europe/Paris', 'HH24:MI')
      || ' (' || round(extract(epoch from now() - s.retour_prevu) / 60) || ' min de retard)'
      || E'\nÉquipage : ' || coalesce(s.equipage, '?'));
    update sorties set alerte_envoyee_le = now() where id = s.id;
    n := n + 1;
  end loop;
  return n;
end $$;

select cron.unschedule('aunl-retards') where exists (select 1 from cron.job where jobname = 'aunl-retards');
select cron.schedule('aunl-retards', '*/5 * * * *', 'select public._verifier_retards()');

-- Purge des alertes de plus d'un an (chaque nuit)
select cron.unschedule('aunl-purge-alertes') where exists (select 1 from cron.job where jobname = 'aunl-purge-alertes');
select cron.schedule('aunl-purge-alertes', '17 3 * * *', $c$delete from public.alertes where cree_le < now() - interval '1 year'$c$);

-- Site de pilotage : journal des alertes et test d'envoi (admin)
create or replace function public.pilotage_alertes(p_jeton text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _session(p_jeton, 'admin');
  return coalesce((select jsonb_agg(jsonb_build_object(
      'type', a.type, 'destinataire', a.destinataire, 'texte', a.texte, 'cree_le', a.cree_le, 'statut', a.statut,
      'http', r.status_code, 'reponse', left(coalesce(r.error_msg, regexp_replace(r.content, '<[^>]+>', ' ', 'g')), 200)
    ) order by a.cree_le desc)
    from (select * from alertes order by cree_le desc limit 30) a
    left join net._http_response r on r.id = a.requete_id), '[]'::jsonb);
end $$;

create or replace function public.pilotage_alerte_test(p_jeton text, p_type text) returns void
language plpgsql security definer set search_path = public as $$
declare a acces;
begin
  a := _session(p_jeton, 'admin');
  if p_type not in ('securite','materiel') then raise exception 'Type inconnu'; end if;
  perform _alerte(p_type, '✅ AUNL · Test des alertes ' || case p_type when 'securite' then 'sécurité (retards)' else 'matériel (signalements)' end || ' envoyé par ' || a.nom);
end $$;

-- Les clés CallMeBot sont des réglages admin comme les numéros
create or replace function public.pilotage_reglage_enregistrer(p_jeton text, p_cle text, p_valeur jsonb) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v jsonb := p_valeur;
begin
  perform _session(p_jeton, case when p_cle = 'taux_horaire_main_oeuvre' then 'commission' else 'admin' end);
  if p_cle not in ('taux_horaire_main_oeuvre','duree_max_sortie_min','alerte_retard_min','pin_encadrant','cle_tablette',
                   'whatsapp_securite','whatsapp_materiel','whatsapp_securite_cle','whatsapp_materiel_cle') then
    raise exception 'Réglage inconnu';
  end if;
  if p_cle = 'cle_tablette' then
    -- 12 caractères sans ambiguïté (pas de i, l, o, 0, 1), en 3 groupes : facile à recopier sur une tablette
    v := to_jsonb((select substr(k, 1, 4) || '-' || substr(k, 5, 4) || '-' || substr(k, 9, 4) from (
           select string_agg(substr('abcdefghjkmnpqrstuvwxyz23456789', get_byte(b, i) % 31 + 1, 1), '' order by i) k
           from (select gen_random_bytes(12) b) x, generate_series(0, 11) i) y));
  elsif p_cle = 'pin_encadrant' and (v #>> '{}') !~ '^\d{4,6}$' then
    raise exception 'Le code encadrant doit faire 4 à 6 chiffres';
  elsif p_cle in ('duree_max_sortie_min','alerte_retard_min') and (v #>> '{}') !~ '^\d+$' then
    raise exception 'Nombre de minutes attendu';
  elsif p_cle in ('whatsapp_securite','whatsapp_materiel') and v is not null and jsonb_typeof(v) = 'string' and replace(v #>> '{}', ' ', '') !~ '^\+\d{8,15}$' then
    raise exception 'Numéro au format international attendu, ex. +33612345678';
  end if;
  insert into parametres (cle, valeur, modifie_le) values (p_cle, coalesce(v, 'null'::jsonb), now())
  on conflict (cle) do update set valeur = excluded.valeur, modifie_le = now();
end $$;

create or replace function public.pilotage_reglages(p_jeton text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a acces; r jsonb;
begin
  a := _session(p_jeton);
  r := jsonb_build_object(
    'taux', _param('taux_horaire_main_oeuvre'),
    'duree_max', _param('duree_max_sortie_min'),
    'alerte_retard', _param('alerte_retard_min'),
    'plan_eau', _param('plan_eau'),
    'racks', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'description', description) order by code) from racks_pelles), '[]'::jsonb));
  if a.role = 'admin' then
    r := r || jsonb_build_object(
      'pin_encadrant', _param('pin_encadrant'),
      'cle_tablette', _param('cle_tablette'),
      'whatsapp_securite', _param('whatsapp_securite'),
      'whatsapp_materiel', _param('whatsapp_materiel'),
      'whatsapp_securite_cle', _param('whatsapp_securite_cle'),
      'whatsapp_materiel_cle', _param('whatsapp_materiel_cle'),
      'acces', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'nom', nom, 'role', role, 'actif', actif, 'derniere_connexion', derniere_connexion) order by nom) from acces), '[]'::jsonb));
  end if;
  return r;
end $$;

revoke execute on function public._alerte(text, text), public._signalement_alerte(), public._verifier_retards() from public, anon, authenticated;
grant execute on function public.pilotage_alertes(text), public.pilotage_alerte_test(text, text) to anon, authenticated;
