-- Cotizador aparte: perfiles, seguridad por rol, catálogo sin costos y cotizaciones externas.
-- Correr UNA vez en Supabase → SQL Editor (o aplicarlo con un token de base de datos).
--
-- Antes de correrlo, el dueño ya existe en auth.users (es el usuario actual de la app).
-- Después de correrlo, crear el usuario de la vendedora en Authentication → Users y
-- agregarla a perfiles con el bloque del final.

begin;

-- ---------------------------------------------------------------------------
-- 1) Perfiles: quién es dueño y quién solo cotiza
-- ---------------------------------------------------------------------------
create table if not exists public.perfiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  rol text not null default 'dueno' check (rol in ('dueno','cotizador')),
  nombre text,
  creado timestamptz not null default now()
);
alter table public.perfiles enable row level security;

-- Es dueño si su usuario está en perfiles con rol 'dueno'.
-- SECURITY DEFINER: puede mirar perfiles sin que RLS lo bloquee (evita el círculo vicioso).
create or replace function public.es_dueno() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.perfiles where user_id = auth.uid() and rol = 'dueno');
$$;
grant execute on function public.es_dueno() to authenticated;

drop policy if exists "perfil_propio" on public.perfiles;
create policy "perfil_propio" on public.perfiles for select to authenticated
  using (user_id = auth.uid() or public.es_dueno());

drop policy if exists "perfiles_dueno" on public.perfiles;
create policy "perfiles_dueno" on public.perfiles for all to authenticated
  using (public.es_dueno()) with check (public.es_dueno());

-- El dueño actual (el único usuario que existía en la app).
insert into public.perfiles (user_id, rol, nombre)
values ('b8e19097-0100-4592-8071-2c3a1e87b61d', 'dueno', 'Jonás')
on conflict (user_id) do update set rol = 'dueno';

-- ---------------------------------------------------------------------------
-- 2) Cerrar las tablas del negocio: solo el dueño
--    (antes cualquier usuario autenticado veía y borraba todo)
-- ---------------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['clientes','facturas','abonos','documentos','ajustes','ventas','gastos','proveedores','precios','inventario','inventario_mov','compras']
  loop
    execute format('drop policy if exists %I on public.%I', 'usuarios_' || t, t);
    execute format('drop policy if exists %I on public.%I', 'dueno_' || t, t);
    execute format('create policy %I on public.%I for all to authenticated using (public.es_dueno()) with check (public.es_dueno())', 'dueno_' || t, t);
  end loop;
end $$;

-- Los archivos de facturas tampoco los ve la vendedora.
drop policy if exists "usuarios_archivos" on storage.objects;
create policy "usuarios_archivos" on storage.objects for all to authenticated
  using (bucket_id = 'facturas' and public.es_dueno())
  with check (bucket_id = 'facturas' and public.es_dueno());

-- ---------------------------------------------------------------------------
-- 3) Catálogo para cotizar: nombre y precio de venta. Nunca costo, margen ni stock.
--    La vista corre como su dueño (postgres), así que puede leer inventario sin abrirlo.
-- ---------------------------------------------------------------------------
create or replace view public.catalogo with (security_invoker = false) as
select
  id,
  nombre,
  empaque,
  paquetes,
  unidades,
  case
    when coalesce(precio, 0) > 0 then precio
    when coalesce(costo, 0) > 0 and ganancia is not null and ganancia >= 0 then round(costo * (1 + ganancia / 100), 2)
    else null
  end as precio,
  precio_paquete,
  precio_unidad,
  (coalesce(stock, 0) > 0) as disponible
from public.inventario;

grant select on public.catalogo to authenticated;

-- ---------------------------------------------------------------------------
-- 4) Cotizaciones hechas por la vendedora
-- ---------------------------------------------------------------------------
create table if not exists public.cotizaciones_ext (
  id uuid primary key default gen_random_uuid(),
  creado timestamptz not null default now(),
  user_id uuid not null default auth.uid(),
  vendedor text,
  cliente_nombre text not null,
  cliente_telefono text,
  fecha date not null default current_date,
  items jsonb not null default '[]',
  total numeric not null default 0,
  notas text,
  estado text not null default 'pendiente'
);
create index if not exists cotizaciones_ext_creado_idx on public.cotizaciones_ext (creado desc);
create index if not exists cotizaciones_ext_user_idx on public.cotizaciones_ext (user_id);
alter table public.cotizaciones_ext enable row level security;

drop policy if exists "cot_ext_insert" on public.cotizaciones_ext;
create policy "cot_ext_insert" on public.cotizaciones_ext for insert to authenticated
  with check (user_id = auth.uid());

drop policy if exists "cot_ext_select" on public.cotizaciones_ext;
create policy "cot_ext_select" on public.cotizaciones_ext for select to authenticated
  using (user_id = auth.uid() or public.es_dueno());

drop policy if exists "cot_ext_update" on public.cotizaciones_ext;
create policy "cot_ext_update" on public.cotizaciones_ext for update to authenticated
  using (public.es_dueno()) with check (public.es_dueno());

drop policy if exists "cot_ext_delete" on public.cotizaciones_ext;
create policy "cot_ext_delete" on public.cotizaciones_ext for delete to authenticated
  using (public.es_dueno());

grant select, insert, update, delete on public.cotizaciones_ext to authenticated;

commit;

-- ---------------------------------------------------------------------------
-- 5) Cuando crees el usuario de ella en Authentication → Users, corre esto
--    cambiando el correo y el nombre:
-- ---------------------------------------------------------------------------
-- insert into public.perfiles (user_id, rol, nombre)
-- select id, 'cotizador', 'Nombre de ella'
-- from auth.users
-- where email = 'correo-de-ella@ejemplo.com'
-- on conflict (user_id) do update set rol = 'cotizador', nombre = excluded.nombre;

-- ---------------------------------------------------------------------------
-- REVERSO (solo si algo sale mal y la app del dueño deja de ver datos):
-- ---------------------------------------------------------------------------
-- do $$
-- declare t text;
-- begin
--   foreach t in array array['clientes','facturas','abonos','documentos','ajustes','ventas','gastos','proveedores','precios','inventario','inventario_mov','compras']
--   loop
--     execute format('drop policy if exists %I on public.%I', 'dueno_' || t, t);
--     execute format('create policy %I on public.%I for all to authenticated using (true) with check (true)', 'usuarios_' || t, t);
--   end loop;
-- end $$;
-- drop policy if exists "usuarios_archivos" on storage.objects;
-- create policy "usuarios_archivos" on storage.objects for all to authenticated
--   using (bucket_id = 'facturas') with check (bucket_id = 'facturas');
