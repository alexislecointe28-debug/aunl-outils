-- 10 · Photos des signalements (app « Signaler » des encadrants)
-- Les photos sont réduites dans le téléphone (JPEG ~1280 px) puis stockées en base,
-- derrière les mêmes contrôles de session que le reste du pilotage.

create table if not exists public.signalement_photos (
  signalement_id uuid primary key references public.signalements(id) on delete cascade,
  data text not null,
  ajoutee_par text,
  cree_le timestamptz not null default now()
);
alter table public.signalement_photos enable row level security;

-- Le JSON d'un signalement indique s'il a une photo
create or replace function public._sig_json(g public.signalements, p_nom text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', g.id, 'bateau_id', g.bateau_id, 'bateau', p_nom, 'description', g.description,
    'bloquant', g.bloquant, 'statut', g.statut, 'cree_le', g.cree_le, 'cree_par', g.cree_par,
    'cout_pieces', g.cout_pieces, 'temps_h', g.temps_h, 'cout', _cout(g),
    'repare_le', g.repare_le, 'intervenant', g.intervenant, 'note', g.note,
    'depuis_sortie', g.sortie_id is not null,
    'photo', exists (select 1 from signalement_photos p where p.signalement_id = g.id),
    'immo_j', case when g.bloquant then round(extract(epoch from coalesce(g.remis_en_service_le, g.repare_le, now()) - g.cree_le) / 86400) end)
$$;

-- Ajout / remplacement de la photo : l'auteur du signalement, ou la commission
create or replace function public.pilotage_signalement_photo_ajouter(p_jeton text, p_id uuid, p_data text) returns void
language plpgsql security definer set search_path = public as $$
declare a acces; g signalements;
begin
  a := _session(p_jeton, 'encadrant');
  select * into g from signalements where id = p_id;
  if not found then raise exception 'Signalement introuvable'; end if;
  if _rang(a.role) < _rang('commission') and coalesce(g.cree_par, '') <> a.nom then
    raise exception 'Seul l''auteur du signalement peut y ajouter une photo';
  end if;
  if p_data is null or p_data !~ '^data:image/(jpeg|png|webp);base64,' then raise exception 'Format de photo non reconnu'; end if;
  if length(p_data) > 1500000 then raise exception 'Photo trop lourde'; end if;
  insert into signalement_photos (signalement_id, data, ajoutee_par) values (p_id, p_data, a.nom)
  on conflict (signalement_id) do update set data = excluded.data, ajoutee_par = excluded.ajoutee_par, cree_le = now();
end $$;

create or replace function public.pilotage_signalement_photo(p_jeton text, p_id uuid) returns text
language plpgsql security definer set search_path = public as $$
begin
  perform _session(p_jeton);
  return (select data from signalement_photos where signalement_id = p_id);
end $$;

-- Derniers signalements créés par l'utilisateur connecté (écran de l'app)
create or replace function public.pilotage_mes_signalements(p_jeton text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a acces;
begin
  a := _session(p_jeton);
  return coalesce((select jsonb_agg(x order by (x->>'cree_le') desc) from (
    select _sig_json(g, b.nom) x from signalements g join bateaux b on b.id = g.bateau_id
    where g.cree_par = a.nom order by g.cree_le desc limit 10) t), '[]'::jsonb);
end $$;

revoke execute on function public._sig_json(public.signalements, text) from public, anon, authenticated;
grant execute on function
  public.pilotage_signalement_photo_ajouter(text, uuid, text),
  public.pilotage_signalement_photo(text, uuid),
  public.pilotage_mes_signalements(text)
to anon, authenticated;
