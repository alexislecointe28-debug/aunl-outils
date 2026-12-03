-- Site de pilotage de la commission matériel (suivi des réparations, parc, rameurs, réglages)
-- Accès par nom + code personnel, rôles : encadrant < commission < admin.
-- Comme pour la tablette : RLS sans règle sur toutes les tables, tout passe par des fonctions vérifiées.

-- ───────────── Comptes et sessions ─────────────
create table if not exists public.acces (
  id uuid primary key default gen_random_uuid(),
  nom text not null,
  role text not null check (role in ('encadrant','commission','admin')),
  code_hash text not null,
  actif boolean not null default true,
  echecs int not null default 0,
  bloque_jusqua timestamptz,
  derniere_connexion timestamptz,
  cree_le timestamptz not null default now()
);
create unique index if not exists acces_nom on public.acces (lower(nom));

create table if not exists public.sessions_pilotage (
  jeton text primary key,
  acces_id uuid not null references public.acces(id) on delete cascade,
  expire_le timestamptz not null default now() + interval '30 days'
);

-- ───────────── Immobilisations (périodes HS / atelier) ─────────────
create table if not exists public.immobilisations (
  id uuid primary key default gen_random_uuid(),
  bateau_id uuid not null references public.bateaux(id) on delete cascade,
  statut text not null check (statut in ('hs','atelier')),
  motif text,
  debut timestamptz not null default now(),
  fin timestamptz
);
create index if not exists immobilisations_bateau on public.immobilisations (bateau_id);

-- Compléments réparations
alter table public.signalements add column if not exists repare_le timestamptz;
alter table public.signalements add column if not exists intervenant text;
alter table public.signalements add column if not exists note text;
alter table public.signalements add column if not exists cree_par text;

alter table public.acces enable row level security;
alter table public.sessions_pilotage enable row level security;
alter table public.immobilisations enable row level security;

insert into public.parametres (cle, valeur) values
  ('whatsapp_securite', 'null'),
  ('whatsapp_materiel', '"+33622287808"')
on conflict (cle) do nothing;

-- Chaque changement de statut d'un bateau ouvre ou ferme une période d'immobilisation
create or replace function public._bateau_statut_trigger() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.statut is distinct from old.statut then
    new.statut_depuis := now();
    if new.statut in ('hs','atelier') and old.statut not in ('hs','atelier') then
      insert into immobilisations (bateau_id, statut, motif) values (new.id, new.statut, new.statut_motif);
    elsif new.statut in ('hs','atelier') and old.statut in ('hs','atelier') then
      update immobilisations set statut = new.statut where bateau_id = new.id and fin is null;
    elsif old.statut in ('hs','atelier') then
      update immobilisations set fin = now() where bateau_id = new.id and fin is null;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists bateau_statut on public.bateaux;
create trigger bateau_statut before update of statut on public.bateaux
  for each row execute function public._bateau_statut_trigger();

-- Bateaux déjà immobilisés au moment de l'installation
insert into public.immobilisations (bateau_id, statut, motif, debut)
select b.id, b.statut, b.statut_motif, b.statut_depuis from public.bateaux b
where b.statut in ('hs','atelier')
  and not exists (select 1 from public.immobilisations i where i.bateau_id = b.id and i.fin is null);

-- ───────────── Outils internes ─────────────
create or replace function public._rang(p_role text) returns int
language sql immutable as $$ select case p_role when 'admin' then 3 when 'commission' then 2 when 'encadrant' then 1 else 0 end $$;

create or replace function public._session(p_jeton text, p_role_min text default 'encadrant') returns public.acces
language plpgsql security definer set search_path = public as $$
declare a acces;
begin
  select ac.* into a from sessions_pilotage s join acces ac on ac.id = s.acces_id
  where s.jeton = p_jeton and s.expire_le > now() and ac.actif;
  if not found then raise exception 'Session expirée : reconnectez-vous'; end if;
  if _rang(a.role) < _rang(p_role_min) then raise exception 'Action réservée au rôle « % »', p_role_min; end if;
  return a;
end $$;

create or replace function public._taux() returns numeric
language sql stable security definer set search_path = public as
$$ select coalesce(nullif(_param('taux_horaire_main_oeuvre') #>> '{}', '')::numeric, 0) $$;

create or replace function public._cout(g public.signalements) returns numeric
language sql stable security definer set search_path = public as
$$ select case when g.cout_pieces is null and g.temps_h is null then null
          else coalesce(g.cout_pieces,0) + coalesce(g.temps_h,0) * _taux() end $$;

create or replace function public._sig_json(g public.signalements, p_nom text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', g.id, 'bateau_id', g.bateau_id, 'bateau', p_nom, 'description', g.description,
    'bloquant', g.bloquant, 'statut', g.statut, 'cree_le', g.cree_le, 'cree_par', g.cree_par,
    'cout_pieces', g.cout_pieces, 'temps_h', g.temps_h, 'cout', _cout(g),
    'repare_le', g.repare_le, 'intervenant', g.intervenant, 'note', g.note,
    'depuis_sortie', g.sortie_id is not null,
    'immo_j', case when g.bloquant then round(extract(epoch from coalesce(g.remis_en_service_le, g.repare_le, now()) - g.cree_le) / 86400) end)
$$;

-- ───────────── Connexion ─────────────
create or replace function public.pilotage_connexion(p_nom text, p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a acces; v_jeton text;
begin
  select * into a from acces where lower(nom) = lower(trim(p_nom)) and actif;
  if not found then
    perform pg_sleep(1);
    return jsonb_build_object('erreur', 'Nom ou code incorrect');
  end if;
  if a.bloque_jusqua > now() then
    return jsonb_build_object('erreur', 'Trop d''essais : réessayez dans quelques minutes');
  end if;
  if a.code_hash <> crypt(coalesce(p_code,''), a.code_hash) then
    update acces set echecs = case when echecs >= 4 then 0 else echecs + 1 end,
                     bloque_jusqua = case when echecs >= 4 then now() + interval '15 minutes' else bloque_jusqua end
    where id = a.id;
    perform pg_sleep(1);
    return jsonb_build_object('erreur', 'Nom ou code incorrect');
  end if;
  v_jeton := encode(gen_random_bytes(24), 'hex');
  insert into sessions_pilotage (jeton, acces_id) values (v_jeton, a.id);
  update acces set echecs = 0, bloque_jusqua = null, derniere_connexion = now() where id = a.id;
  delete from sessions_pilotage where expire_le < now();
  return jsonb_build_object('jeton', v_jeton, 'nom', a.nom, 'role', a.role);
end $$;

create or replace function public.pilotage_moi(p_jeton text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a acces;
begin
  a := _session(p_jeton);
  return jsonb_build_object('nom', a.nom, 'role', a.role);
end $$;

create or replace function public.pilotage_deconnexion(p_jeton text) returns void
language sql security definer set search_path = public as
$$ delete from sessions_pilotage where jeton = p_jeton $$;

-- ───────────── Tableau de bord ─────────────
create or replace function public.pilotage_tableau(p_jeton text, p_debut date, p_fin date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d timestamptz; f timestamptz; r jsonb;
begin
  perform _session(p_jeton);
  d := p_debut::timestamp at time zone 'Europe/Paris';
  f := (p_fin + 1)::timestamp at time zone 'Europe/Paris';
  with rep as (
    select g.* from signalements g where g.statut = 'repare' and coalesce(g.repare_le, g.remis_en_service_le, g.cree_le) >= d and coalesce(g.repare_le, g.remis_en_service_le, g.cree_le) < f
  ), imm as (
    select i.bateau_id, greatest(0, extract(epoch from least(coalesce(i.fin, now()), f) - greatest(i.debut, d)) / 86400) j
    from immobilisations i where i.debut < f and coalesce(i.fin, now()) > d
  )
  select jsonb_build_object(
    'taux', _taux(),
    'pieces', (select coalesce(sum(cout_pieces),0) from rep),
    'heures', (select coalesce(sum(temps_h),0) from rep),
    'main_oeuvre', (select coalesce(sum(temps_h),0) * _taux() from rep),
    'entretien', (select coalesce(sum(cout),0) from carnet_bateau where cout is not null and date >= d and date < f),
    'nb_reparations', (select count(*) from rep),
    'delai_moyen_j', (select round(avg(extract(epoch from coalesce(repare_le, remis_en_service_le) - cree_le) / 86400)::numeric, 1) from rep where coalesce(repare_le, remis_en_service_le) is not null),
    'immo_j', (select round(coalesce(sum(j),0)::numeric) from imm),
    'immo_bateaux', (select count(distinct bateau_id) from imm where j > 0),
    'immobilises', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'nom', nom, 'statut', statut, 'motif', statut_motif, 'depuis', statut_depuis) order by statut_depuis)
                     from bateaux where statut in ('hs','atelier')), '[]'::jsonb),
    'ouverts', (select count(*) from signalements where statut in ('ouvert','en_cours')),
    'sorties', (select count(*) from sorties where depart >= d and depart < f),
    'reparations', coalesce((select jsonb_agg(x order by x->>'cree_le' desc) from (
        select _sig_json(g, b.nom) x from signalements g join bateaux b on b.id = g.bateau_id
        where g.statut in ('ouvert','en_cours') or (g.cree_le >= d and g.cree_le < f)
           or (coalesce(g.repare_le, g.cree_le) >= d and coalesce(g.repare_le, g.cree_le) < f)
        order by g.cree_le desc limit 300) t), '[]'::jsonb),
    'top', coalesce((select jsonb_agg(t order by (t->>'cout')::numeric desc, (t->>'immo_j')::numeric desc) from (
        select t from (
          select jsonb_build_object('id', b.id, 'nom', b.nom,
            'cout', coalesce((select sum(coalesce(rep.cout_pieces,0) + coalesce(rep.temps_h,0) * _taux()) from rep where rep.bateau_id = b.id),0)
                    + coalesce((select sum(cout) from carnet_bateau c where c.bateau_id = b.id and c.cout is not null and c.date >= d and c.date < f),0),
            'immo_j', coalesce((select round(sum(j)::numeric) from imm where imm.bateau_id = b.id),0)) t
          from bateaux b) s0
        where (t->>'cout')::numeric > 0 or (t->>'immo_j')::numeric > 0
        order by (t->>'cout')::numeric desc, (t->>'immo_j')::numeric desc limit 8) s), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- ───────────── Parc ─────────────
create or replace function public.pilotage_parc(p_jeton text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d timestamptz;
begin
  perform _session(p_jeton);
  d := make_date(extract(year from now() - interval '8 months')::int, 9, 1)::timestamp at time zone 'Europe/Paris';
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', b.id, 'nom', b.nom, 'type', b.type, 'repere', b.repere, 'usage', b.usage, 'prive', b.prive,
      'proprietaire', b.proprietaire, 'statut', b.statut, 'motif', b.statut_motif, 'depuis', b.statut_depuis,
      'lieu', b.lieu, 'pelles_couple', b.pelles_couple, 'pelles_pointe', b.pelles_pointe, 'numeros_pelles', b.numeros_pelles,
      'sur_l_eau', exists (select 1 from sorties s where s.bateau_id = b.id and s.retour is null),
      'ouverts', (select count(*) from signalements g where g.bateau_id = b.id and g.statut in ('ouvert','en_cours')),
      'bloque', exists (select 1 from signalements g where g.bateau_id = b.id and g.bloquant and g.statut in ('ouvert','en_cours')),
      'sorties_saison', (select count(*) from sorties s where s.bateau_id = b.id and s.depart >= d),
      'derniere_sortie', (select max(depart) from sorties s where s.bateau_id = b.id)
    ) order by b.nom) from bateaux b), '[]'::jsonb);
end $$;

create or replace function public.pilotage_bateau(p_jeton text, p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare b bateaux; d timestamptz;
begin
  perform _session(p_jeton);
  select * into b from bateaux where id = p_id;
  if not found then raise exception 'Bateau introuvable'; end if;
  d := make_date(extract(year from now() - interval '8 months')::int, 9, 1)::timestamp at time zone 'Europe/Paris';
  return to_jsonb(b) || jsonb_build_object(
    'sur_l_eau', exists (select 1 from sorties s where s.bateau_id = b.id and s.retour is null),
    'sorties_saison', (select count(*) from sorties s where s.bateau_id = b.id and s.depart >= d),
    'heures_saison', (select round(coalesce(sum(extract(epoch from coalesce(retour, now()) - depart)),0) / 3600) from sorties s where s.bateau_id = b.id and s.depart >= d),
    'derniere_sortie', (select max(depart) from sorties s where s.bateau_id = b.id),
    'cout_total', (select coalesce(sum(_cout(g)),0) from signalements g where g.bateau_id = b.id and g.statut = 'repare')
                  + (select coalesce(sum(cout),0) from carnet_bateau c where c.bateau_id = b.id),
    'immo_total_j', (select round(coalesce(sum(extract(epoch from coalesce(fin, now()) - debut)),0) / 86400) from immobilisations i where i.bateau_id = b.id),
    'signalements', coalesce((select jsonb_agg(_sig_json(g, b.nom) order by g.cree_le desc) from signalements g where g.bateau_id = b.id), '[]'::jsonb),
    'immobilisations', coalesce((select jsonb_agg(jsonb_build_object('statut', statut, 'motif', motif, 'debut', debut, 'fin', fin,
        'jours', round(extract(epoch from coalesce(fin, now()) - debut) / 86400)) order by debut desc) from immobilisations i where i.bateau_id = b.id), '[]'::jsonb),
    'carnet', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'type', type, 'texte', texte, 'date', date, 'cout', cout) order by date desc) from carnet_bateau c where c.bateau_id = b.id), '[]'::jsonb)
  );
end $$;

create or replace function public.pilotage_bateau_enregistrer(p_jeton text, p_data jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare a acces; v_id uuid := nullif(p_data->>'id','')::uuid;
begin
  a := _session(p_jeton, 'commission');
  if coalesce(trim(p_data->>'nom'),'') = '' then raise exception 'Le nom est obligatoire'; end if;
  if coalesce(trim(p_data->>'type'),'') = '' then raise exception 'Le type est obligatoire'; end if;
  if v_id is null then
    insert into bateaux (nom, type, usage) values (trim(p_data->>'nom'), trim(p_data->>'type'), coalesce(nullif(p_data->>'usage',''),'L/C')) returning id into v_id;
    insert into carnet_bateau (bateau_id, type, texte) values (v_id, 'note', 'Fiche créée par ' || a.nom);
  end if;
  update bateaux set
    nom = trim(p_data->>'nom'), type = trim(p_data->>'type'),
    repere = nullif(trim(p_data->>'repere'),''), usage = coalesce(nullif(p_data->>'usage',''), usage),
    porteur = nullif(trim(p_data->>'porteur'),''), marque = nullif(trim(p_data->>'marque'),''),
    modele = nullif(trim(p_data->>'modele'),''), annee = nullif(p_data->>'annee','')::int,
    prive = coalesce((p_data->>'prive')::boolean, false), proprietaire = nullif(trim(p_data->>'proprietaire'),''),
    lieu = nullif(trim(p_data->>'lieu'),''), pelles_couple = nullif(trim(p_data->>'pelles_couple'),''),
    pelles_pointe = nullif(trim(p_data->>'pelles_pointe'),''), numeros_pelles = nullif(trim(p_data->>'numeros_pelles'),'')
  where id = v_id;
  return v_id;
end $$;

create or replace function public.pilotage_bateau_statut(p_jeton text, p_id uuid, p_statut text, p_motif text default null) returns void
language plpgsql security definer set search_path = public as $$
declare a acces; b bateaux; v_lib text;
begin
  a := _session(p_jeton, case when p_statut in ('inactif','prete') then 'commission' else 'encadrant' end);
  select * into b from bateaux where id = p_id;
  if not found then raise exception 'Bateau introuvable'; end if;
  if p_statut not in ('en_service','atelier','hs','inactif','prete') then raise exception 'Statut inconnu'; end if;
  update bateaux set statut = p_statut, statut_motif = case when p_statut = 'en_service' then null else nullif(trim(p_motif),'') end where id = p_id;
  if p_statut = 'en_service' then
    -- Remis en service à la main : les signalements encore ouverts ne bloquent plus la tablette
    update signalements set bloquant = false where bateau_id = p_id and bloquant and statut in ('ouvert','en_cours');
  end if;
  v_lib := case p_statut when 'en_service' then 'En service' when 'atelier' then 'À l''atelier' when 'hs' then 'Hors service'
                         when 'inactif' then 'Inactif' else 'Prêté' end;
  insert into carnet_bateau (bateau_id, type, texte)
  values (p_id, 'statut', v_lib || coalesce(' : ' || nullif(trim(p_motif),''), '') || ' (' || a.nom || ')');
end $$;

create or replace function public.pilotage_carnet_ajouter(p_jeton text, p_bateau uuid, p_type text, p_texte text, p_cout numeric default null, p_date date default null) returns void
language plpgsql security definer set search_path = public as $$
declare a acces;
begin
  a := _session(p_jeton, 'encadrant');
  if coalesce(trim(p_texte),'') = '' then raise exception 'Texte vide'; end if;
  if p_type not in ('entretien','reglage','note','reparation') then raise exception 'Type inconnu'; end if;
  if p_cout is not null and _rang(a.role) < 2 then raise exception 'Saisie d''un coût réservée à la commission'; end if;
  insert into carnet_bateau (bateau_id, type, texte, cout, date)
  values (p_bateau, p_type, trim(p_texte) || ' (' || a.nom || ')', p_cout,
          coalesce((p_date + time '12:00') at time zone 'Europe/Paris', now()));
end $$;

create or replace function public.pilotage_carnet_supprimer(p_jeton text, p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _session(p_jeton, 'commission');
  delete from carnet_bateau where id = p_id;
end $$;

-- ───────────── Signalements / réparations ─────────────
create or replace function public.pilotage_signalement_enregistrer(p_jeton text, p_data jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare a acces; v_id uuid := nullif(p_data->>'id','')::uuid; g signalements; v_bateau uuid; v_statut text;
begin
  if v_id is null then
    a := _session(p_jeton, 'encadrant');
    v_bateau := (p_data->>'bateau_id')::uuid;
    if coalesce(trim(p_data->>'description'),'') = '' then raise exception 'Décrivez le problème'; end if;
    insert into signalements (bateau_id, description, bloquant, cree_par)
    values (v_bateau, trim(p_data->>'description'), coalesce((p_data->>'bloquant')::boolean,false), a.nom)
    returning id into v_id;
    if coalesce((p_data->>'bloquant')::boolean,false) then
      update bateaux set statut = 'hs', statut_motif = trim(p_data->>'description') where id = v_bateau and statut in ('en_service','atelier');
      insert into carnet_bateau (bateau_id, type, texte) values (v_bateau, 'statut', 'Bloqué : ' || trim(p_data->>'description') || ' (' || a.nom || ')');
    end if;
    return v_id;
  end if;

  a := _session(p_jeton, 'commission');
  select * into g from signalements where id = v_id;
  if not found then raise exception 'Signalement introuvable'; end if;
  v_statut := coalesce(nullif(p_data->>'statut',''), g.statut);
  if v_statut not in ('ouvert','en_cours','repare','annule') then raise exception 'Statut inconnu'; end if;
  update signalements set
    description = coalesce(nullif(trim(p_data->>'description'),''), description),
    statut = v_statut,
    bloquant = case when v_statut in ('repare','annule') then bloquant else coalesce((p_data->>'bloquant')::boolean, bloquant) end,
    cout_pieces = nullif(replace(p_data->>'cout_pieces', ',', '.'),'')::numeric,
    temps_h = nullif(replace(p_data->>'temps_h', ',', '.'),'')::numeric,
    intervenant = nullif(trim(p_data->>'intervenant'),''),
    note = nullif(trim(p_data->>'note'),''),
    repare_le = case when v_statut = 'repare'
                     then coalesce((nullif(p_data->>'repare_le','')::date + time '12:00') at time zone 'Europe/Paris', repare_le, now())
                     else null end
  where id = v_id;

  if v_statut = 'repare' and g.statut <> 'repare' then
    insert into carnet_bateau (bateau_id, type, texte)
    values (g.bateau_id, 'reparation', 'Réparé : ' || g.description || ' (' || a.nom || ')');
  end if;

  -- Remise en service si demandé et plus aucun signalement bloquant ouvert
  if coalesce((p_data->>'remettre_en_service')::boolean, false) then
    update signalements set remis_en_service_le = coalesce(remis_en_service_le, now()) where id = v_id;
    if not exists (select 1 from signalements where bateau_id = g.bateau_id and bloquant and statut in ('ouvert','en_cours')) then
      update bateaux set statut = 'en_service', statut_motif = null where id = g.bateau_id and statut in ('hs','atelier');
      insert into carnet_bateau (bateau_id, type, texte) values (g.bateau_id, 'statut', 'Remis en service (' || a.nom || ')');
    end if;
  end if;
  return v_id;
end $$;

create or replace function public.pilotage_signalements(p_jeton text, p_tous boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _session(p_jeton);
  return coalesce((select jsonb_agg(_sig_json(g, b.nom) order by g.cree_le desc)
    from signalements g join bateaux b on b.id = g.bateau_id
    where p_tous or g.statut in ('ouvert','en_cours')), '[]'::jsonb);
end $$;

-- ───────────── Rameurs ─────────────
create or replace function public.pilotage_rameurs(p_jeton text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d timestamptz;
begin
  perform _session(p_jeton);
  d := make_date(extract(year from now() - interval '8 months')::int, 9, 1)::timestamp at time zone 'Europe/Paris';
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', m.id, 'prenom', m.prenom, 'nom', m.nom, 'categorie', m.categorie, 'actif', m.actif,
      'licence', m.licence, 'a_verifier', m.a_verifier,
      'sorties_saison', (select count(*) from sortie_rameurs sr join sorties s on s.id = sr.sortie_id where sr.rameur_id = m.id and s.depart >= d),
      'derniere_sortie', (select max(s.depart) from sortie_rameurs sr join sorties s on s.id = sr.sortie_id where sr.rameur_id = m.id)
    ) order by m.nom, m.prenom) from rameurs m), '[]'::jsonb);
end $$;

create or replace function public.pilotage_rameur_enregistrer(p_jeton text, p_data jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid := nullif(p_data->>'id','')::uuid;
begin
  perform _session(p_jeton, 'encadrant');
  if coalesce(trim(p_data->>'prenom'),'') = '' or coalesce(trim(p_data->>'nom'),'') = '' then raise exception 'Prénom et nom obligatoires'; end if;
  if coalesce(p_data->>'categorie','') not in ('loisir','competition') then raise exception 'Catégorie inconnue'; end if;
  if v_id is null then
    insert into rameurs (prenom, nom, categorie, licence)
    values (trim(p_data->>'prenom'), trim(p_data->>'nom'), p_data->>'categorie', nullif(trim(p_data->>'licence'),''))
    returning id into v_id;
  else
    update rameurs set prenom = trim(p_data->>'prenom'), nom = trim(p_data->>'nom'), categorie = p_data->>'categorie',
      licence = nullif(trim(p_data->>'licence'),''), actif = coalesce((p_data->>'actif')::boolean, actif), a_verifier = false
    where id = v_id;
  end if;
  return v_id;
end $$;

create or replace function public.pilotage_rameur_supprimer(p_jeton text, p_id uuid) returns text
language plpgsql security definer set search_path = public as $$
begin
  perform _session(p_jeton, 'commission');
  if exists (select 1 from sortie_rameurs where rameur_id = p_id) then
    update rameurs set actif = false, a_verifier = false where id = p_id;
    return 'desactive';
  end if;
  delete from rameurs where id = p_id;
  return 'supprime';
end $$;

-- ───────────── Registre des sorties ─────────────
create or replace function public.pilotage_sorties(p_jeton text, p_debut date, p_fin date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d timestamptz; f timestamptz;
begin
  perform _session(p_jeton);
  d := p_debut::timestamp at time zone 'Europe/Paris';
  f := (p_fin + 1)::timestamp at time zone 'Europe/Paris';
  return jsonb_build_object(
    'sorties', coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'bateau', b.nom, 'type', b.type, 'depart', s.depart, 'retour_prevu', s.retour_prevu, 'retour', s.retour,
        'materiel_ok', s.materiel_ok, 'par_encadrant', s.cloturee_par_encadrant,
        'rameurs', (select coalesce(jsonb_agg(m.prenom || ' ' || m.nom order by sr.place), '[]'::jsonb)
                    from sortie_rameurs sr join rameurs m on m.id = sr.rameur_id where sr.sortie_id = s.id),
        'signalement', (select string_agg(g.description, ' · ') from signalements g where g.sortie_id = s.id)
      ) order by s.depart desc) from sorties s join bateaux b on b.id = s.bateau_id where s.depart >= d and s.depart < f), '[]'::jsonb),
    'nb_rameurs', (select count(distinct sr.rameur_id) from sortie_rameurs sr join sorties s on s.id = sr.sortie_id where s.depart >= d and s.depart < f),
    'heures', (select round(coalesce(sum(extract(epoch from coalesce(retour, now()) - depart)),0) / 3600) from sorties where depart >= d and depart < f)
  );
end $$;

create or replace function public.pilotage_sortie_cloturer(p_jeton text, p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _session(p_jeton, 'encadrant');
  update sorties set retour = now(), cloturee_par_encadrant = true where id = p_id and retour is null;
end $$;

-- ───────────── Réglages ─────────────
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
      'acces', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'nom', nom, 'role', role, 'actif', actif, 'derniere_connexion', derniere_connexion) order by nom) from acces), '[]'::jsonb));
  end if;
  return r;
end $$;

create or replace function public.pilotage_reglage_enregistrer(p_jeton text, p_cle text, p_valeur jsonb) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v jsonb := p_valeur;
begin
  perform _session(p_jeton, case when p_cle = 'taux_horaire_main_oeuvre' then 'commission' else 'admin' end);
  if p_cle not in ('taux_horaire_main_oeuvre','duree_max_sortie_min','alerte_retard_min','pin_encadrant','cle_tablette','whatsapp_securite','whatsapp_materiel') then
    raise exception 'Réglage inconnu';
  end if;
  if p_cle = 'cle_tablette' then
    v := to_jsonb(encode(gen_random_bytes(18), 'base64'));
    v := to_jsonb(translate(v #>> '{}', '+/=', '-_'));
  elsif p_cle = 'pin_encadrant' and (v #>> '{}') !~ '^\d{4,6}$' then
    raise exception 'Le code encadrant doit faire 4 à 6 chiffres';
  elsif p_cle in ('duree_max_sortie_min','alerte_retard_min') and (v #>> '{}') !~ '^\d+$' then
    raise exception 'Nombre de minutes attendu';
  end if;
  insert into parametres (cle, valeur, modifie_le) values (p_cle, v, now())
  on conflict (cle) do update set valeur = excluded.valeur, modifie_le = now();
end $$;

create or replace function public.pilotage_rack_enregistrer(p_jeton text, p_code text, p_description text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _session(p_jeton, 'commission');
  if coalesce(trim(p_code),'') = '' or coalesce(trim(p_description),'') = '' then raise exception 'Code et description obligatoires'; end if;
  insert into racks_pelles (code, description) values (trim(p_code), trim(p_description))
  on conflict (code) do update set description = excluded.description;
end $$;

create or replace function public.pilotage_rack_supprimer(p_jeton text, p_code text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _session(p_jeton, 'commission');
  delete from racks_pelles where code = p_code;
end $$;

create or replace function public.pilotage_acces_enregistrer(p_jeton text, p_data jsonb) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare a acces; v_id uuid := nullif(p_data->>'id','')::uuid; v_code text := nullif(p_data->>'code','');
begin
  a := _session(p_jeton, 'admin');
  if coalesce(trim(p_data->>'nom'),'') = '' then raise exception 'Nom obligatoire'; end if;
  if coalesce(p_data->>'role','') not in ('encadrant','commission','admin') then raise exception 'Rôle inconnu'; end if;
  if v_code is not null and length(v_code) < 6 then raise exception 'Le code doit faire au moins 6 caractères'; end if;
  if v_id is null then
    if v_code is null then raise exception 'Choisissez un code pour ce compte'; end if;
    insert into acces (nom, role, code_hash) values (trim(p_data->>'nom'), p_data->>'role', crypt(v_code, gen_salt('bf')))
    returning id into v_id;
  else
    if v_id = a.id and (p_data->>'role' <> 'admin' or not coalesce((p_data->>'actif')::boolean, true)) then
      raise exception 'Vous ne pouvez pas retirer vos propres droits d''admin';
    end if;
    update acces set nom = trim(p_data->>'nom'), role = p_data->>'role', actif = coalesce((p_data->>'actif')::boolean, actif),
      code_hash = case when v_code is null then code_hash else crypt(v_code, gen_salt('bf')) end,
      echecs = 0, bloque_jusqua = null
    where id = v_id;
    if not coalesce((p_data->>'actif')::boolean, true) or v_code is not null then
      delete from sessions_pilotage where acces_id = v_id and jeton <> p_jeton;
    end if;
  end if;
  return v_id;
end $$;

create or replace function public.pilotage_mon_code(p_jeton text, p_ancien text, p_nouveau text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare a acces;
begin
  a := _session(p_jeton);
  if a.code_hash <> crypt(coalesce(p_ancien,''), a.code_hash) then raise exception 'Code actuel incorrect'; end if;
  if length(coalesce(p_nouveau,'')) < 6 then raise exception 'Le code doit faire au moins 6 caractères'; end if;
  update acces set code_hash = crypt(p_nouveau, gen_salt('bf')) where id = a.id;
end $$;

-- ───────────── Droits ─────────────
revoke execute on function public._session(text, text), public._taux(), public._cout(public.signalements),
  public._sig_json(public.signalements, text), public._bateau_statut_trigger() from public, anon, authenticated;

grant execute on function
  public.pilotage_connexion(text, text), public.pilotage_moi(text), public.pilotage_deconnexion(text),
  public.pilotage_tableau(text, date, date), public.pilotage_parc(text), public.pilotage_bateau(text, uuid),
  public.pilotage_bateau_enregistrer(text, jsonb), public.pilotage_bateau_statut(text, uuid, text, text),
  public.pilotage_carnet_ajouter(text, uuid, text, text, numeric, date), public.pilotage_carnet_supprimer(text, uuid),
  public.pilotage_signalement_enregistrer(text, jsonb), public.pilotage_signalements(text, boolean),
  public.pilotage_rameurs(text), public.pilotage_rameur_enregistrer(text, jsonb), public.pilotage_rameur_supprimer(text, uuid),
  public.pilotage_sorties(text, date, date), public.pilotage_sortie_cloturer(text, uuid),
  public.pilotage_reglages(text), public.pilotage_reglage_enregistrer(text, text, jsonb),
  public.pilotage_rack_enregistrer(text, text, text), public.pilotage_rack_supprimer(text, text),
  public.pilotage_acces_enregistrer(text, jsonb), public.pilotage_mon_code(text, text, text)
to anon, authenticated;

-- Premier compte admin (code à changer depuis le site) :
-- insert into public.acces (nom, role, code_hash) values ('Alexis', 'admin', extensions.crypt('CODE_A_DEFINIR', extensions.gen_salt('bf')));

-- Suppression d'un bateau : définitive s'il n'a aucun historique, sinon retrait du parc (inactif)
create or replace function public.pilotage_bateau_supprimer(p_jeton text, p_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare a acces;
begin
  a := _session(p_jeton, 'commission');
  if exists (select 1 from sorties where bateau_id = p_id) or exists (select 1 from signalements where bateau_id = p_id) then
    if exists (select 1 from sorties where bateau_id = p_id and retour is null) then raise exception 'Ce bateau est sur l''eau'; end if;
    update bateaux set statut = 'inactif', statut_motif = 'Retiré du parc' where id = p_id;
    insert into carnet_bateau (bateau_id, type, texte) values (p_id, 'statut', 'Retiré du parc (' || a.nom || ')');
    return 'inactif';
  end if;
  delete from carnet_bateau where bateau_id = p_id;
  delete from bateaux where id = p_id;
  return 'supprime';
end $$;
grant execute on function public.pilotage_bateau_supprimer(text, uuid) to anon, authenticated;
