-- Fonctions de la tablette du cahier de sortie
alter table public.rameurs add column if not exists a_verifier boolean not null default false;

insert into public.parametres (cle, valeur) values
  ('cle_tablette', '"CLE_TABLETTE_A_DEFINIR"'),
  ('pin_encadrant', '"PIN_A_DEFINIR"')
on conflict (cle) do nothing;

create or replace function public._param(p text) returns jsonb
language sql stable security definer set search_path = public as
$$ select valeur from parametres where cle = p $$;

create or replace function public._check_cle(p_cle text) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if p_cle is null or p_cle <> (_param('cle_tablette') #>> '{}') then
    raise exception 'Tablette non autorisée';
  end if;
end $$;

create or replace function public._check_pin(p_pin text) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if p_pin is null or p_pin <> (_param('pin_encadrant') #>> '{}') then
    raise exception 'Code encadrant incorrect';
  end if;
end $$;

-- État complet affiché par la tablette
create or replace function public.tablette_etat(p_cle text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  perform _check_cle(p_cle);
  select jsonb_build_object(
    'plan_eau', _param('plan_eau'),
    'duree_max_min', _param('duree_max_sortie_min'),
    'alerte_retard_min', _param('alerte_retard_min'),
    'bateaux', coalesce((select jsonb_agg(jsonb_build_object(
        'id', b.id, 'nom', b.nom, 'type', b.type, 'repere', b.repere, 'usage', b.usage,
        'prive', b.prive, 'statut', b.statut, 'motif', b.statut_motif, 'lieu', b.lieu,
        'pelles_couple', b.pelles_couple, 'pelles_pointe', b.pelles_pointe,
        'numeros_pelles', b.numeros_pelles,
        'sur_l_eau', exists (select 1 from sorties s where s.bateau_id = b.id and s.retour is null),
        'bloque', exists (select 1 from signalements g where g.bateau_id = b.id and g.bloquant and g.statut in ('ouvert','en_cours'))
      ) order by b.nom) from bateaux b where b.statut <> 'inactif'), '[]'::jsonb),
    'racks', coalesce((select jsonb_object_agg(code, description) from racks_pelles), '{}'::jsonb),
    'sorties', coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'bateau_id', s.bateau_id, 'bateau', b.nom, 'type', b.type,
        'depart', s.depart, 'retour_prevu', s.retour_prevu,
        'rameurs', (select coalesce(jsonb_agg(m.prenom || ' ' || left(m.nom,1) || '.' order by sr.place), '[]'::jsonb)
                    from sortie_rameurs sr join rameurs m on m.id = sr.rameur_id where sr.sortie_id = s.id)
      ) order by s.retour_prevu) from sorties s join bateaux b on b.id = s.bateau_id where s.retour is null), '[]'::jsonb),
    'rameurs', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'prenom', m.prenom, 'nom', m.nom, 'categorie', m.categorie) order by m.nom, m.prenom)
      from rameurs m where m.actif), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- Suggestions d'équipage pour un bateau et un créneau
create or replace function public.tablette_suggestions(p_cle text, p_bateau uuid, p_rameur uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  perform _check_cle(p_cle);
  select jsonb_build_object(
    'equipages', coalesce((
      select jsonb_agg(jsonb_build_object('ids', ids, 'nb', nb) order by nb desc)
      from (
        select ids, count(*) nb from (
          select s.id, array_agg(sr.rameur_id order by sr.place, sr.rameur_id) ids
          from sorties s join sortie_rameurs sr on sr.sortie_id = s.id
          where s.bateau_id = p_bateau and s.depart > now() - interval '365 days'
          group by s.id) t
        group by ids order by count(*) desc limit 3) e), '[]'::jsonb),
    'partenaires', coalesce((
      select jsonb_agg(rid) from (
        select sr2.rameur_id rid, count(*) nb
        from sortie_rameurs sr1 join sortie_rameurs sr2 on sr2.sortie_id = sr1.sortie_id and sr2.rameur_id <> sr1.rameur_id
        join sorties s on s.id = sr1.sortie_id
        where sr1.rameur_id = p_rameur and s.depart > now() - interval '365 days'
        group by sr2.rameur_id order by count(*) desc limit 6) p), '[]'::jsonb),
    'creneau', coalesce((
      select jsonb_agg(rid) from (
        select sr.rameur_id rid, count(*) nb
        from sorties s join sortie_rameurs sr on sr.sortie_id = s.id
        where extract(isodow from s.depart at time zone 'Europe/Paris') = extract(isodow from now() at time zone 'Europe/Paris')
          and abs(extract(hour from s.depart at time zone 'Europe/Paris') - extract(hour from now() at time zone 'Europe/Paris')) <= 1
          and s.depart > now() - interval '120 days'
        group by sr.rameur_id order by count(*) desc limit 8) c), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- Départ
create or replace function public.tablette_depart(p_cle text, p_bateau uuid, p_rameurs uuid[], p_duree_min int) returns uuid
language plpgsql security definer set search_path = public as $$
declare b bateaux; v_id uuid; v_max int; i int;
begin
  perform _check_cle(p_cle);
  if not coalesce((_param('plan_eau')->>'ouvert')::boolean, true) then
    raise exception 'Plan d''eau fermé : départ impossible';
  end if;
  select * into b from bateaux where id = p_bateau;
  if not found then raise exception 'Bateau inconnu'; end if;
  if b.statut not in ('en_service') then raise exception 'Ce bateau n''est pas disponible (%)', b.statut; end if;
  if exists (select 1 from sorties where bateau_id = p_bateau and retour is null) then raise exception 'Ce bateau est déjà sur l''eau'; end if;
  if exists (select 1 from signalements where bateau_id = p_bateau and bloquant and statut in ('ouvert','en_cours')) then
    raise exception 'Ce bateau est bloqué suite à un signalement'; end if;
  if coalesce(array_length(p_rameurs,1),0) = 0 then raise exception 'Choisissez au moins un rameur'; end if;
  if b.usage = 'C' and exists (select 1 from rameurs where id = any(p_rameurs) and categorie = 'loisir') then
    raise exception 'Bateau réservé à la compétition';
  end if;
  v_max := coalesce((_param('duree_max_sortie_min') #>> '{}')::int, 120);
  if p_duree_min is null or p_duree_min <= 0 or p_duree_min > v_max then raise exception 'Durée invalide'; end if;
  insert into sorties (bateau_id, depart, retour_prevu) values (p_bateau, now(), now() + make_interval(mins => p_duree_min)) returning id into v_id;
  for i in 1 .. array_length(p_rameurs,1) loop
    insert into sortie_rameurs (sortie_id, rameur_id, place) values (v_id, p_rameurs[i], i);
  end loop;
  return v_id;
end $$;

-- Retour (+ signalement éventuel)
create or replace function public.tablette_retour(p_cle text, p_sortie uuid, p_ok boolean, p_description text default null, p_bloquant boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare s sorties;
begin
  perform _check_cle(p_cle);
  select * into s from sorties where id = p_sortie and retour is null;
  if not found then raise exception 'Sortie introuvable ou déjà clôturée'; end if;
  update sorties set retour = now(), materiel_ok = p_ok where id = p_sortie;
  if not p_ok then
    insert into signalements (bateau_id, sortie_id, description, bloquant)
    values (s.bateau_id, p_sortie, coalesce(nullif(trim(p_description),''), 'Problème signalé sans détail'), coalesce(p_bloquant,false));
    if p_bloquant then
      update bateaux set statut = 'hs', statut_motif = p_description, statut_depuis = now() where id = s.bateau_id;
      insert into carnet_bateau (bateau_id, type, texte) values (s.bateau_id, 'statut', 'Bloqué au retour de sortie : ' || coalesce(p_description,''));
    end if;
  end if;
end $$;

-- Signalement hors sortie
create or replace function public.tablette_signaler(p_cle text, p_bateau uuid, p_description text, p_bloquant boolean default false) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _check_cle(p_cle);
  insert into signalements (bateau_id, description, bloquant) values (p_bateau, p_description, coalesce(p_bloquant,false));
  if p_bloquant then
    update bateaux set statut = 'hs', statut_motif = p_description, statut_depuis = now() where id = p_bateau;
    insert into carnet_bateau (bateau_id, type, texte) values (p_bateau, 'statut', 'Bloqué depuis la tablette : ' || p_description);
  end if;
end $$;

-- Nouveau rameur saisi à la tablette (à vérifier par un admin)
create or replace function public.tablette_ajouter_rameur(p_cle text, p_prenom text, p_nom text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform _check_cle(p_cle);
  if coalesce(trim(p_prenom),'') = '' or coalesce(trim(p_nom),'') = '' then raise exception 'Prénom et nom obligatoires'; end if;
  insert into rameurs (prenom, nom, categorie, a_verifier) values (initcap(trim(p_prenom)), upper(trim(p_nom)), 'loisir', true) returning id into v_id;
  return v_id;
end $$;

-- Encadrant
create or replace function public.encadrant_plan_eau(p_cle text, p_pin text, p_ouvert boolean, p_motif text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _check_cle(p_cle); perform _check_pin(p_pin);
  update parametres set valeur = jsonb_build_object('ouvert', p_ouvert, 'motif', case when p_ouvert then null else p_motif end), modifie_le = now() where cle = 'plan_eau';
end $$;

create or replace function public.encadrant_cloturer(p_cle text, p_pin text, p_sortie uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _check_cle(p_cle); perform _check_pin(p_pin);
  update sorties set retour = now(), cloturee_par_encadrant = true where id = p_sortie and retour is null;
end $$;

create or replace function public.encadrant_prolonger(p_cle text, p_pin text, p_sortie uuid, p_min int) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _check_cle(p_cle); perform _check_pin(p_pin);
  update sorties set retour_prevu = retour_prevu + make_interval(mins => p_min) where id = p_sortie and retour is null;
end $$;

create or replace function public.encadrant_verifier(p_cle text, p_pin text) returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  perform _check_cle(p_cle); perform _check_pin(p_pin); return true;
end $$;

-- Droits : seules les fonctions tablette/encadrant sont appelables sans connexion
revoke execute on function public._param(text), public._check_cle(text), public._check_pin(text) from public, anon, authenticated;
grant execute on function public.tablette_etat(text), public.tablette_suggestions(text, uuid, uuid),
  public.tablette_depart(text, uuid, uuid[], int), public.tablette_retour(text, uuid, boolean, text, boolean),
  public.tablette_signaler(text, uuid, text, boolean), public.tablette_ajouter_rameur(text, text, text),
  public.encadrant_plan_eau(text, text, boolean, text), public.encadrant_cloturer(text, text, uuid),
  public.encadrant_prolonger(text, text, uuid, int), public.encadrant_verifier(text, text) to anon, authenticated;

select 'ok' as resultat;
