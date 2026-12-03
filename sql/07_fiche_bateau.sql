-- Fiche bateau complète : n° de série (plaque constructeur), poids, date de fabrication, acquisition, valeurs, commentaire
alter table public.bateaux add column if not exists numero_serie text, add column if not exists poids_kg numeric(6,2),
  add column if not exists date_fabrication text, add column if not exists annee_acquisition int,
  add column if not exists valeur_achat numeric(10,2), add column if not exists valeur_remplacement numeric(10,2),
  add column if not exists valeur_venale numeric(10,2), add column if not exists commentaire text;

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
    numero_serie = nullif(trim(p_data->>'numero_serie'),''), poids_kg = nullif(replace(p_data->>'poids_kg', ',', '.'),'')::numeric,
    date_fabrication = nullif(trim(p_data->>'date_fabrication'),''), annee_acquisition = nullif(p_data->>'annee_acquisition','')::int,
    valeur_achat = nullif(replace(p_data->>'valeur_achat', ',', '.'),'')::numeric,
    valeur_remplacement = nullif(replace(p_data->>'valeur_remplacement', ',', '.'),'')::numeric,
    valeur_venale = nullif(replace(p_data->>'valeur_venale', ',', '.'),'')::numeric,
    commentaire = nullif(trim(p_data->>'commentaire'),''),
    lieu = nullif(trim(p_data->>'lieu'),''), pelles_couple = nullif(trim(p_data->>'pelles_couple'),''),
    pelles_pointe = nullif(trim(p_data->>'pelles_pointe'),''), numeros_pelles = nullif(trim(p_data->>'numeros_pelles'),'')
  where id = v_id;
  return v_id;
end $$;

create or replace function public.pilotage_parc(p_jeton text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d timestamptz;
begin
  perform _session(p_jeton);
  d := make_date(extract(year from now() - interval '8 months')::int, 9, 1)::timestamp at time zone 'Europe/Paris';
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', b.id, 'nom', b.nom, 'type', b.type, 'repere', b.repere, 'usage', b.usage, 'prive', b.prive,
      'proprietaire', b.proprietaire, 'marque', b.marque, 'numero_serie', b.numero_serie, 'statut', b.statut, 'motif', b.statut_motif, 'depuis', b.statut_depuis,
      'lieu', b.lieu, 'pelles_couple', b.pelles_couple, 'pelles_pointe', b.pelles_pointe, 'numeros_pelles', b.numeros_pelles,
      'sur_l_eau', exists (select 1 from sorties s where s.bateau_id = b.id and s.retour is null),
      'ouverts', (select count(*) from signalements g where g.bateau_id = b.id and g.statut in ('ouvert','en_cours')),
      'bloque', exists (select 1 from signalements g where g.bateau_id = b.id and g.bloquant and g.statut in ('ouvert','en_cours')),
      'sorties_saison', (select count(*) from sorties s where s.bateau_id = b.id and s.depart >= d),
      'derniere_sortie', (select max(depart) from sorties s where s.bateau_id = b.id)
    ) order by b.nom) from bateaux b), '[]'::jsonb);
end $$;
