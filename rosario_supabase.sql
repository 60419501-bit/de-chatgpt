-- =====================================================================
--  ROSARIO · Tienda de chocolates  ·  Script de base de datos (Supabase)
--  Cómo usarlo: Supabase → SQL Editor → New query → pega TODO → Run
--  Se puede ejecutar varias veces sin problema.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- 1) USUARIOS SIN CONFIRMAR CORREO
--    Cada usuario nuevo queda confirmado al instante.
-- ---------------------------------------------------------------------
create or replace function public.rosario_autoconfirm()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.email_confirmed_at := coalesce(new.email_confirmed_at, now());
  return new;
end $$;

drop trigger if exists rosario_autoconfirm on auth.users;
create trigger rosario_autoconfirm
  before insert on auth.users
  for each row execute function public.rosario_autoconfirm();

-- confirma también a quienes se registraron antes y quedaron pendientes
update auth.users set email_confirmed_at = now() where email_confirmed_at is null;

-- ---------------------------------------------------------------------
-- 2) TABLAS
-- ---------------------------------------------------------------------
create table if not exists public.perfiles (
  id      uuid primary key references auth.users(id) on delete cascade,
  email   text,
  nombre  text,
  rol     text not null default 'cliente' check (rol in ('cliente','admin')),
  creado  timestamptz not null default now()
);

create table if not exists public.productos (
  id          bigint generated always as identity primary key,
  nombre      text not null,
  descripcion text default '',
  precio      numeric(10,2) not null check (precio > 0),
  categoria   text default 'Otros',
  emoji       text default '🍫',
  gradiente   text default '#5a2e1b,#8a4a2b',
  img         text default '',
  agotado     boolean not null default false,
  creado      timestamptz not null default now()
);

create table if not exists public.pedidos (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  email      text,
  nombre     text,
  items      jsonb not null default '[]'::jsonb,
  total      numeric(10,2) not null,
  metodo     text not null default 'yape' check (metodo in ('yape','tarjeta','whatsapp')),
  estado     text not null default 'pendiente'
             check (estado in ('pendiente','comprobante enviado','pagado','entregado','cancelado')),
  comprobante text default '',
  creado     timestamptz not null default now()
);

create table if not exists public.reportes (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  email       text,
  pedido_id   bigint references public.pedidos(id) on delete set null,
  descripcion text not null,
  foto        text default '',
  estado      text not null default 'abierto' check (estado in ('abierto','resuelto')),
  creado      timestamptz not null default now()
);

create table if not exists public.favoritos (
  user_id     uuid not null references auth.users(id) on delete cascade,
  producto_id bigint not null references public.productos(id) on delete cascade,
  primary key (user_id, producto_id)
);

create table if not exists public.resenas (
  id       bigint generated always as identity primary key,
  user_id  uuid not null unique references auth.users(id) on delete cascade,
  nombre   text not null,
  estrellas int not null check (estrellas between 1 and 5),
  texto    text not null check (char_length(texto) between 3 and 400),
  creado   timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 3) PERFIL AUTOMÁTICO AL CREAR UN USUARIO
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.perfiles (id, email, nombre)
  values (new.id, new.email,
          coalesce(nullif(new.raw_user_meta_data->>'name',''), split_part(new.email,'@',1)))
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- crea el perfil de usuarios que ya existían
insert into public.perfiles (id, email, nombre)
select u.id, u.email, coalesce(nullif(u.raw_user_meta_data->>'name',''), split_part(u.email,'@',1))
from auth.users u
on conflict (id) do nothing;

-- ---------------------------------------------------------------------
-- 4) ¿QUIÉN ES ADMIN?
-- ---------------------------------------------------------------------
create or replace function public.es_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.perfiles where id = auth.uid() and rol = 'admin');
$$;

-- ---------------------------------------------------------------------
-- 5) FUNCIONES DE PEDIDO (el total lo calcula el servidor, no el navegador)
-- ---------------------------------------------------------------------
create or replace function public.crear_pedido(p_items jsonb, p_metodo text default 'yape')
returns public.pedidos language plpgsql security definer set search_path = public as $$
declare
  it jsonb; pr public.productos; q int;
  arr jsonb := '[]'::jsonb; tot numeric := 0;
  per public.perfiles; r public.pedidos;
begin
  if auth.uid() is null then raise exception 'Debes ingresar para hacer un pedido'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Tu pedido está vacío';
  end if;
  for it in select value from jsonb_array_elements(p_items) loop
    q := (it->>'q')::int;
    select * into pr from public.productos where id = (it->>'id')::bigint;
    if not found then raise exception 'Un producto ya no existe'; end if;
    if pr.agotado then raise exception '% está agotado', pr.nombre; end if;
    if q is null or q < 1 or q > 50 then raise exception 'Cantidad no válida'; end if;
    arr := arr || jsonb_build_object('id', pr.id, 'n', pr.nombre, 'p', pr.precio, 'q', q, 'e', pr.emoji);
    tot := tot + pr.precio * q;
  end loop;
  select * into per from public.perfiles where id = auth.uid();
  insert into public.pedidos (user_id, email, nombre, items, total, metodo)
  values (auth.uid(), per.email, per.nombre, arr, tot,
          case when p_metodo in ('yape','tarjeta','whatsapp') then p_metodo else 'yape' end)
  returning * into r;
  return r;
end $$;

create or replace function public.adjuntar_comprobante(p_id bigint, p_path text)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.pedidos
     set comprobante = p_path, estado = 'comprobante enviado'
   where id = p_id and user_id = auth.uid() and estado in ('pendiente','comprobante enviado');
  if not found then raise exception 'No se pudo adjuntar el comprobante a este pedido'; end if;
end $$;

create or replace function public.cancelar_pedido(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.pedidos set estado = 'cancelado'
   where id = p_id and user_id = auth.uid() and estado = 'pendiente';
  if not found then raise exception 'Solo se puede cancelar un pedido pendiente'; end if;
end $$;

revoke all on function public.crear_pedido(jsonb, text)       from public, anon;
revoke all on function public.adjuntar_comprobante(bigint, text) from public, anon;
revoke all on function public.cancelar_pedido(bigint)          from public, anon;
grant execute on function public.crear_pedido(jsonb, text)       to authenticated;
grant execute on function public.adjuntar_comprobante(bigint, text) to authenticated;
grant execute on function public.cancelar_pedido(bigint)          to authenticated;

-- ---------------------------------------------------------------------
-- 6) SEGURIDAD (RLS): cada quien ve solo lo suyo; el admin ve todo
-- ---------------------------------------------------------------------
alter table public.perfiles   enable row level security;
alter table public.productos  enable row level security;
alter table public.pedidos    enable row level security;
alter table public.reportes   enable row level security;
alter table public.favoritos  enable row level security;
alter table public.resenas    enable row level security;

-- perfiles
drop policy if exists perfiles_ver on public.perfiles;
create policy perfiles_ver on public.perfiles for select using (id = auth.uid() or public.es_admin());
drop policy if exists perfiles_admin on public.perfiles;
create policy perfiles_admin on public.perfiles for update using (public.es_admin()) with check (public.es_admin());

-- productos: todos los ven, solo el admin modifica
drop policy if exists productos_ver on public.productos;
create policy productos_ver on public.productos for select using (true);
drop policy if exists productos_admin_ins on public.productos;
create policy productos_admin_ins on public.productos for insert with check (public.es_admin());
drop policy if exists productos_admin_upd on public.productos;
create policy productos_admin_upd on public.productos for update using (public.es_admin()) with check (public.es_admin());
drop policy if exists productos_admin_del on public.productos;
create policy productos_admin_del on public.productos for delete using (public.es_admin());

-- pedidos: se crean con crear_pedido(); aquí solo se leen y el admin cambia el estado
drop policy if exists pedidos_ver on public.pedidos;
create policy pedidos_ver on public.pedidos for select using (user_id = auth.uid() or public.es_admin());
drop policy if exists pedidos_admin_upd on public.pedidos;
create policy pedidos_admin_upd on public.pedidos for update using (public.es_admin()) with check (public.es_admin());

-- reportes
drop policy if exists reportes_ver on public.reportes;
create policy reportes_ver on public.reportes for select using (user_id = auth.uid() or public.es_admin());
drop policy if exists reportes_ins on public.reportes;
create policy reportes_ins on public.reportes for insert with check (user_id = auth.uid());
drop policy if exists reportes_admin_upd on public.reportes;
create policy reportes_admin_upd on public.reportes for update using (public.es_admin()) with check (public.es_admin());

-- favoritos
drop policy if exists favoritos_todo on public.favoritos;
create policy favoritos_todo on public.favoritos for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- reseñas: todos las leen; solo clientes con un pedido pagado/entregado escriben
drop policy if exists resenas_ver on public.resenas;
create policy resenas_ver on public.resenas for select using (true);
drop policy if exists resenas_ins on public.resenas;
create policy resenas_ins on public.resenas for insert with check (
  user_id = auth.uid() and exists (
    select 1 from public.pedidos p
    where p.user_id = auth.uid() and p.estado in ('pagado','entregado')));
drop policy if exists resenas_upd on public.resenas;
create policy resenas_upd on public.resenas for update
  using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists resenas_del on public.resenas;
create policy resenas_del on public.resenas for delete using (user_id = auth.uid() or public.es_admin());

-- ---------------------------------------------------------------------
-- 7) FOTOS (Storage)
--    productos    → públicas (las ve cualquiera, solo el admin sube)
--    comprobantes → privadas (comprobantes de Yape y fotos de reportes)
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('productos', 'productos', true, 3145728, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = true, file_size_limit = 3145728,
  allowed_mime_types = array['image/jpeg','image/png','image/webp'];

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('comprobantes', 'comprobantes', false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = false, file_size_limit = 5242880,
  allowed_mime_types = array['image/jpeg','image/png','image/webp'];

drop policy if exists "productos ver" on storage.objects;
create policy "productos ver" on storage.objects for select using (bucket_id = 'productos');
drop policy if exists "productos admin subir" on storage.objects;
create policy "productos admin subir" on storage.objects for insert with check (bucket_id = 'productos' and public.es_admin());
drop policy if exists "productos admin cambiar" on storage.objects;
create policy "productos admin cambiar" on storage.objects for update using (bucket_id = 'productos' and public.es_admin());
drop policy if exists "productos admin borrar" on storage.objects;
create policy "productos admin borrar" on storage.objects for delete using (bucket_id = 'productos' and public.es_admin());

drop policy if exists "comprobantes subir propios" on storage.objects;
create policy "comprobantes subir propios" on storage.objects for insert
  with check (bucket_id = 'comprobantes' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "comprobantes ver" on storage.objects;
create policy "comprobantes ver" on storage.objects for select
  using (bucket_id = 'comprobantes' and ((storage.foldername(name))[1] = auth.uid()::text or public.es_admin()));

-- ---------------------------------------------------------------------
-- 8) ADMINISTRADOR (ya confirmado, listo para entrar)
--    Correo:      lareyccolomita@gmail.com
--    Contraseña:  ccoloma
-- ---------------------------------------------------------------------
do $$
declare uid uuid;
begin
  select id into uid from auth.users where email = 'lareyccolomita@gmail.com';

  if uid is null then
    uid := gen_random_uuid();
    insert into auth.users (
      instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
      raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
      confirmation_token, recovery_token, email_change_token_new, email_change)
    values (
      '00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated',
      'lareyccolomita@gmail.com', crypt('ccoloma', gen_salt('bf')), now(),
      '{"provider":"email","providers":["email"]}', '{"name":"Yeral (Admin)"}', now(), now(),
      '', '', '', '');

    insert into auth.identities (id, user_id, provider_id, identity_data, provider,
                                 last_sign_in_at, created_at, updated_at)
    values (gen_random_uuid(), uid, uid::text,
            jsonb_build_object('sub', uid::text, 'email', 'lareyccolomita@gmail.com', 'email_verified', true),
            'email', now(), now(), now());
  else
    update auth.users
       set encrypted_password = crypt('ccoloma', gen_salt('bf')),
           email_confirmed_at = coalesce(email_confirmed_at, now())
     where id = uid;
  end if;

  insert into public.perfiles (id, email, nombre, rol)
  values (uid, 'lareyccolomita@gmail.com', 'Yeral (Admin)', 'admin')
  on conflict (id) do update set rol = 'admin';
end $$;

-- ---------------------------------------------------------------------
-- 9) PRODUCTOS INICIALES (solo si la tabla está vacía)
-- ---------------------------------------------------------------------
insert into public.productos (nombre, descripcion, precio, categoria, emoji, gradiente, img)
select * from (values
 ('Barra 70% cacao','Intensa y sedosa.',12,'Barras','🍫','#5a2e1b,#8a4a2b','https://images.unsplash.com/photo-1614088685112-0a760b71a3c8?auto=format&fit=crop&q=75&w=900'),
 ('Bombones surtidos','Caja de 12 sabores.',25,'Bombones','🎁','#c62400,#ff6600','https://images.unsplash.com/photo-1767510533183-425731f088a7?auto=format&fit=crop&q=75&w=900'),
 ('Chocolate para taza','Tableta para chocolate caliente.',15,'Bebidas','☕','#7a4228,#c9873f','https://images.unsplash.com/photo-1603052875230-416ab3bc0545?auto=format&fit=crop&q=75&w=900'),
 ('Trufas de cacao','Rellenas, bañadas en cacao.',18,'Bombones','🟤','#3b1f14,#7a4228','https://images.unsplash.com/photo-1772984962742-12b59bd478dd?auto=format&fit=crop&q=75&w=900'),
 ('Cacao en polvo','100% puro, sin azúcar.',14,'Bebidas','🥛','#5a2e1b,#a0653a','https://images.unsplash.com/photo-1770123366817-743776f66d6a?auto=format&fit=crop&q=75&w=900'),
 ('Barra con quinua','Crocante y andina.',13,'Barras','🌾','#8a4a2b,#fcc400','https://images.unsplash.com/photo-1638194645412-1d0b4c53ffed?auto=format&fit=crop&q=75&w=900'),
 ('Alfajores bañados','Suaves, con manjar.',16,'Dulces','🍪','#c9873f,#fcc400','https://images.unsplash.com/photo-1659055939237-bc2be8be2f14?auto=format&fit=crop&q=75&w=900'),
 ('Chocotejas','Tradición en cada bocado.',20,'Dulces','🍬','#c62400,#8a4a2b','https://images.unsplash.com/photo-1599599810769-bcde5a160d32?auto=format&fit=crop&q=75&w=900')
) as v(nombre, descripcion, precio, categoria, emoji, gradiente, img)
where not exists (select 1 from public.productos);
