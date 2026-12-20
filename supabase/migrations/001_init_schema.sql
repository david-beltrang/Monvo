-- Tipos enumerados
create type public.account_type as enum (
  'CASH',
  'BANK',
  'WALLET',
  'CREDIT_CARD'
);

create type public.tx_type as enum (
  'INCOME',
  'EXPENSE'
);

-- Cuentas (incluye Efectivo, Nequi, bancos y tarjetas)
create table public.accounts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  name text not null check (char_length(trim(name)) > 0),
  type public.account_type not null,
  balance_cop bigint not null default 0,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (user_id, name)
);

-- Categorías (separadas por ingreso o gasto)
create table public.categories (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  name text not null check (char_length(trim(name)) > 0),
  type public.tx_type not null,
  created_at timestamptz not null default now(),
  unique (user_id, name, type)
);

-- Transacciones (ingresos y gastos, sin centavos, sin fechas futuras)
create table public.transactions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  idempotency_key uuid not null unique,
  account_id uuid not null references public.accounts(id) on delete restrict,
  category_id uuid not null references public.categories(id) on delete restrict,
  title text not null check (char_length(trim(title)) > 0),
  type public.tx_type not null,
  amount_cop bigint not null check (amount_cop > 0),
  occurred_at timestamptz not null check (occurred_at <= now()),
  created_at timestamptz not null default now()
);

-- Transferencias internas (neutras en flujo de caja neto)
create table public.transfers (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  idempotency_key uuid not null unique,
  from_account_id uuid not null references public.accounts(id) on delete restrict,
  to_account_id uuid not null references public.accounts(id) on delete restrict,
  amount_cop bigint not null check (amount_cop > 0),
  note text,
  occurred_at timestamptz not null check (occurred_at <= now()),
  created_at timestamptz not null default now(),
  check (from_account_id <> to_account_id)
);

-- Umbrales mensuales por categoría
create table public.budget_thresholds (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  category_id uuid not null references public.categories(id) on delete cascade,
  monthly_limit_cop bigint not null check (monthly_limit_cop > 0),
  warning_percent integer not null default 80 check (warning_percent between 1 and 100),
  created_at timestamptz not null default now(),
  unique (user_id, category_id)
);