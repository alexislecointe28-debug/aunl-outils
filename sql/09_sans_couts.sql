-- Abandon du suivi financier des réparations (déc. 2026) : seule la durée d'immobilisation est suivie,
-- calculée de la date de blocage (passage HS ou atelier) à la date de déblocage (remise en service).
create or replace function public.pilotage_tableau(p_jeton text, p_debut date, p_fin date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d timestamptz; f timestamptz; r jsonb;
begin
  perform _session(p_jeton);
  d := p_debut::timestamp at time zone 'Europe/Paris';
  f := (p_fin + 1)::timestamp at time zone 'Europe/Paris';
  with imm as (
    select i.*, greatest(0, extract(epoch from least(coalesce(i.fin, now()), f) - greatest(i.debut, d)) / 86400) j
    from immobilisations i where i.debut < f and coalesce(i.fin, now()) > d
  )
  select jsonb_build_object(
    'immo_j', (select round(coalesce(sum(j),0)::numeric) from imm),
    'immo_bateaux', (select count(distinct bateau_id) from imm where j > 0),
    'nb_periodes', (select count(*) from imm),
    'duree_moy_j', (select round(avg(extract(epoch from fin - debut) / 86400)::numeric, 1) from immobilisations where fin >= d and fin < f),
    'nb_debloques', (select count(*) from immobilisations where fin >= d and fin < f),
    'immobilises', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'nom', nom, 'statut', statut, 'motif', statut_motif, 'depuis', statut_depuis,
                       'jours', round(extract(epoch from now() - statut_depuis) / 86400)) order by statut_depuis)
                     from bateaux where statut in ('hs','atelier')), '[]'::jsonb),
    'ouverts', (select count(*) from signalements where statut in ('ouvert','en_cours')),
    'sorties', (select count(*) from sorties where depart >= d and depart < f),
    'reparations', coalesce((select jsonb_agg(x order by x->>'cree_le' desc) from (
        select _sig_json(g, b.nom) x from signalements g join bateaux b on b.id = g.bateau_id
        where g.statut in ('ouvert','en_cours') or (g.cree_le >= d and g.cree_le < f)
           or (coalesce(g.repare_le, g.cree_le) >= d and coalesce(g.repare_le, g.cree_le) < f)
        order by g.cree_le desc limit 300) t), '[]'::jsonb),
    'top', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'nom', t.nom, 'type', t.type, 'immo_j', t.jours, 'periodes', t.n) order by t.jours desc)
        from (select b.id, b.nom, b.type, round(sum(imm.j)::numeric) jours, count(*) n
              from imm join bateaux b on b.id = imm.bateau_id group by b.id, b.nom, b.type
              having sum(imm.j) > 0 order by sum(imm.j) desc limit 10) t), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- Correction des dates d'une période d'immobilisation (blocage / déblocage saisis en retard)
create or replace function public.pilotage_immobilisation_modifier(p_jeton text, p_id uuid, p_debut date, p_fin date) returns void
language plpgsql security definer set search_path = public as $$
declare i immobilisations;
begin
  perform _session(p_jeton, 'commission');
  select * into i from immobilisations where id = p_id;
  if not found then raise exception 'Période introuvable'; end if;
  if p_debut is null then raise exception 'Date de blocage obligatoire'; end if;
  if p_fin is not null and p_fin < p_debut then raise exception 'Le déblocage doit suivre le blocage'; end if;
  if p_fin is null and i.fin is not null then raise exception 'Une période terminée ne peut pas être rouverte ici'; end if;
  update immobilisations set
    debut = (p_debut + (debut at time zone 'Europe/Paris')::time) at time zone 'Europe/Paris',
    fin = case when p_fin is null then null else (p_fin + coalesce((fin at time zone 'Europe/Paris')::time, time '12:00')) at time zone 'Europe/Paris' end
  where id = p_id;
end $$;

-- Les périodes portent leur identifiant pour pouvoir être corrigées depuis la fiche bateau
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
    'immo_total_j', (select round(coalesce(sum(extract(epoch from coalesce(fin, now()) - debut)),0) / 86400) from immobilisations i where i.bateau_id = b.id),
    'immo_saison_j', (select round(coalesce(sum(extract(epoch from coalesce(fin, now()) - greatest(debut, d))),0) / 86400) from immobilisations i where i.bateau_id = b.id and coalesce(fin, now()) > d),
    'signalements', coalesce((select jsonb_agg(_sig_json(g, b.nom) order by g.cree_le desc) from signalements g where g.bateau_id = b.id), '[]'::jsonb),
    'immobilisations', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'statut', statut, 'motif', motif, 'debut', debut, 'fin', fin,
        'jours', round(extract(epoch from coalesce(fin, now()) - debut) / 86400)) order by debut desc) from immobilisations i where i.bateau_id = b.id), '[]'::jsonb),
    'carnet', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'type', type, 'texte', texte, 'date', date) order by date desc) from carnet_bateau c where c.bateau_id = b.id), '[]'::jsonb)
  );
end $$;

grant execute on function public.pilotage_immobilisation_modifier(text, uuid, date, date) to anon, authenticated;
