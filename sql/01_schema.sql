-- Outils AUNL : cahier de sortie + suivi des réparations
-- Base commune (Supabase, projet aunl-outils)

create extension if not exists pgcrypto;

-- Parc des bateaux (source : Registre Bateaux du SharePoint)
create table public.bateaux (
  id uuid primary key default gen_random_uuid(),
  nom text not null,
  type text not null,
  repere text,
  usage text not null check (usage in ('L','C','L/C','P')),
  porteur text,
  marque text,
  modele text,
  annee int,
  prive boolean not null default false,
  proprietaire text,
  statut text not null default 'en_service'
    check (statut in ('en_service','atelier','hs','inactif','prete')),
  statut_motif text,
  statut_depuis timestamptz not null default now(),
  created_at timestamptz not null default now()
);

-- Rameurs (source : fichier licences)
create table public.rameurs (
  id uuid primary key default gen_random_uuid(),
  prenom text not null,
  nom text not null,
  categorie text not null default 'competition'
    check (categorie in ('loisir','competition')),
  actif boolean not null default true,
  licence text unique,
  created_at timestamptz not null default now()
);

-- Sorties (registre obligatoire)
create table public.sorties (
  id uuid primary key default gen_random_uuid(),
  bateau_id uuid not null references public.bateaux(id),
  depart timestamptz not null default now(),
  retour_prevu timestamptz not null,
  retour timestamptz,
  materiel_ok boolean,
  cloturee_par_encadrant boolean not null default false,
  alerte_envoyee_le timestamptz,
  created_at timestamptz not null default now(),
  check (retour_prevu > depart)
);
create index sorties_en_cours on public.sorties (bateau_id) where retour is null;

create table public.sortie_rameurs (
  sortie_id uuid not null references public.sorties(id) on delete cascade,
  rameur_id uuid not null references public.rameurs(id),
  place int,
  primary key (sortie_id, rameur_id)
);

-- Signalements et réparations
create table public.signalements (
  id uuid primary key default gen_random_uuid(),
  bateau_id uuid not null references public.bateaux(id),
  sortie_id uuid references public.sorties(id),
  description text not null,
  photo_url text,
  bloquant boolean not null default false,
  statut text not null default 'ouvert'
    check (statut in ('ouvert','en_cours','repare','annule')),
  cree_le timestamptz not null default now(),
  cout_pieces numeric(10,2),
  temps_h numeric(6,2),
  remis_en_service_le timestamptz
);

-- Historique libre de chaque bateau (entretien, réglage, note, changement de statut)
create table public.carnet_bateau (
  id uuid primary key default gen_random_uuid(),
  bateau_id uuid not null references public.bateaux(id),
  type text not null check (type in ('entretien','reglage','note','statut','reparation')),
  texte text not null,
  date timestamptz not null default now(),
  cout numeric(10,2)
);

-- Réglages (taux horaire, plan d'eau, destinataires des alertes…)
create table public.parametres (
  cle text primary key,
  valeur jsonb not null,
  modifie_le timestamptz not null default now()
);

insert into public.parametres (cle, valeur) values
  ('plan_eau', '{"ouvert": true, "motif": null}'),
  ('taux_horaire_main_oeuvre', 'null'),
  ('duree_max_sortie_min', '120'),
  ('alerte_retard_min', '30');

-- RLS activée sur toutes les tables (aucun accès tant que les règles ne sont pas posées)
alter table public.bateaux enable row level security;
alter table public.rameurs enable row level security;
alter table public.sorties enable row level security;
alter table public.sortie_rameurs enable row level security;
alter table public.signalements enable row level security;
alter table public.carnet_bateau enable row level security;
alter table public.parametres enable row level security;
