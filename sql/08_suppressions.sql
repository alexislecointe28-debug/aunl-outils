-- Suppression d'un signalement ou d'une sortie saisis par erreur (ou de test), avec leurs traces

-- Interne : supprime un signalement, l'immobilisation et les lignes de carnet qu'il a créées,
-- et remet le bateau en service s'il n'était bloqué que par lui
create or replace function public._supprimer_signalement(p_id uuid, p_par text) returns void
language plpgsql security definer set search_path = public as $$
declare g signalements; b bateaux;
begin
  select * into g from signalements where id = p_id;
  if not found then return; end if;
  delete from signalements where id = p_id;
  select * into b from bateaux where id = g.bateau_id;
  -- traces créées au même moment que le signalement (blocage, réparation, remise en service)
  delete from carnet_bateau c where c.bateau_id = g.bateau_id and c.type in ('statut','reparation')
    and (c.date between g.cree_le - interval '1 minute' and g.cree_le + interval '1 minute'
         or c.texte like '%' || g.description || '%'
         or (c.texte like 'Remis en service%' and g.remis_en_service_le is not null
             and c.date between g.remis_en_service_le - interval '1 minute' and g.remis_en_service_le + interval '1 minute'));
  if g.bloquant or b.statut in ('hs','atelier') then
    if not exists (select 1 from signalements where bateau_id = g.bateau_id and bloquant and statut in ('ouvert','en_cours')) then
      delete from immobilisations where bateau_id = g.bateau_id and debut between g.cree_le - interval '1 minute' and g.cree_le + interval '1 minute';
      if b.statut in ('hs','atelier') and abs(extract(epoch from b.statut_depuis - g.cree_le)) < 60 then
        update bateaux set statut = 'en_service', statut_motif = null where id = g.bateau_id;
        -- la remise en service ne doit pas créer de période : on retire celle que le déclencheur vient de fermer
        delete from immobilisations where bateau_id = g.bateau_id and debut between g.cree_le - interval '1 minute' and g.cree_le + interval '1 minute';
      end if;
    end if;
  end if;
end $$;

create or replace function public.pilotage_signalement_supprimer(p_jeton text, p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare a acces;
begin
  a := _session(p_jeton, 'commission');
  perform _supprimer_signalement(p_id, a.nom);
end $$;

-- Suppression d'une sortie du registre (admin) : ses rameurs et ses signalements partent avec elle
create or replace function public.pilotage_sortie_supprimer(p_jeton text, p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare a acces; g record;
begin
  a := _session(p_jeton, 'admin');
  for g in select id from signalements where sortie_id = p_id loop
    perform _supprimer_signalement(g.id, a.nom);
  end loop;
  delete from sortie_rameurs where sortie_id = p_id;
  delete from sorties where id = p_id;
end $$;

revoke execute on function public._supprimer_signalement(uuid, text) from public, anon, authenticated;
grant execute on function public.pilotage_signalement_supprimer(text, uuid), public.pilotage_sortie_supprimer(text, uuid) to anon, authenticated;
