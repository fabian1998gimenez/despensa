-- =====================================================================
-- Despensa Santa Clara · Base de datos (Supabase / PostgreSQL)
-- Inventario, ventas, crédito, caja por usuario, envases y garantías.
-- Todas las escrituras pasan por funciones que validan el rol.
-- =====================================================================
create extension if not exists pgcrypto;

-- ---------- Tablas ----------
create table if not exists public.perfiles(
  id uuid primary key references auth.users(id) on delete cascade,
  nombre text not null default '',
  email text,
  rol text not null default 'pendiente' check (rol in ('admin','empleado','pendiente','inactivo')),
  creado timestamptz not null default now()
);

create table if not exists public.config(
  id int primary key default 1 check (id = 1),
  negocio text not null default 'Despensa Santa Clara',
  limite_defecto bigint not null default 100000,
  promo_mix_precio bigint not null default 12000,
  envases_chica int not null default 0,
  envases_grande int not null default 0
);
insert into public.config(id) values (1) on conflict do nothing;

create table if not exists public.productos(
  id uuid primary key default gen_random_uuid(),
  sku text not null unique,
  nombre text not null,
  categoria text not null default 'General',
  precio bigint not null default 0 check (precio >= 0),
  stock int not null default 0,
  minimo int not null default 0,
  promo_cant int not null default 0,
  promo_precio bigint not null default 0,
  promo_grupo text,
  envase text not null default '' check (envase in ('','chica','grande')),
  activo boolean not null default true,
  creado timestamptz not null default now()
);

create table if not exists public.costos(
  producto_id uuid primary key references public.productos(id) on delete cascade,
  costo bigint not null default 0
);

create table if not exists public.clientes(
  id uuid primary key default gen_random_uuid(),
  nombre text not null,
  doc text not null default '',
  tel text not null default '',
  limite bigint not null default 0,
  nota text not null default '',
  compromiso date,
  activo boolean not null default true,
  creado timestamptz not null default now(),
  creado_por text
);

create table if not exists public.cajas(
  id uuid primary key default gen_random_uuid(),
  usuario uuid not null references public.perfiles(id),
  usuario_nombre text,
  apertura timestamptz not null default now(),
  monto_inicial bigint not null default 0,
  cierre timestamptz,
  esperado bigint,
  contado bigint,
  diferencia bigint,
  nota text
);
create unique index if not exists una_caja_abierta on public.cajas(usuario) where cierre is null;

create table if not exists public.ventas(
  id uuid primary key default gen_random_uuid(),
  numero bigint generated always as identity,
  fecha timestamptz not null default now(),
  usuario uuid, usuario_nombre text,
  caja_id uuid references public.cajas(id),
  cliente_id uuid references public.clientes(id),
  cliente_nombre text,
  metodo text not null,
  items jsonb not null,
  subtotal bigint not null,
  descuento bigint not null default 0,
  garantia bigint not null default 0,
  total bigint not null,
  recibido bigint, vuelto bigint,
  compromiso date,
  trae_chica int not null default 0, trae_grande int not null default 0,
  anulada boolean not null default false,
  anulada_por text, anulada_fecha timestamptz
);

create table if not exists public.venta_costos(
  venta_id uuid primary key references public.ventas(id) on delete cascade,
  costo bigint not null default 0
);

create table if not exists public.movimientos(
  id bigint generated always as identity primary key,
  fecha timestamptz not null default now(),
  producto_id uuid, sku text, nombre text,
  tipo text not null, cantidad int not null, stock_resultante int,
  referencia text, usuario uuid, usuario_nombre text
);

create table if not exists public.cuenta(
  id bigint generated always as identity primary key,
  fecha timestamptz not null default now(),
  cliente_id uuid not null references public.clientes(id),
  tipo text not null check (tipo in ('cargo','pago','anul')),
  monto bigint not null,
  metodo text, referencia text,
  venta_id uuid, compromiso date,
  usuario uuid, usuario_nombre text, caja_id uuid
);

create table if not exists public.garantias(
  id uuid primary key default gen_random_uuid(),
  fecha timestamptz not null default now(),
  venta_id uuid references public.ventas(id),
  cliente_id uuid references public.clientes(id),
  nombre text not null,
  envases_chica int not null default 0,
  envases_grande int not null default 0,
  monto bigint not null default 0,
  metodo text,
  estado text not null default 'pendiente' check (estado in ('pendiente','devuelta','anulada')),
  usuario uuid, usuario_nombre text, caja_id uuid,
  devuelta_fecha timestamptz, devuelta_por text, devuelta_caja uuid
);

-- ---------- Ayudantes de rol ----------
create or replace function public.mi_rol() returns text
language sql stable security definer set search_path = public as
$$ select rol from perfiles where id = auth.uid() $$;

create or replace function public.es_admin() returns boolean
language sql stable security definer set search_path = public as
$$ select coalesce((select rol = 'admin' from perfiles where id = auth.uid()), false) $$;

create or replace function public.es_activo() returns boolean
language sql stable security definer set search_path = public as
$$ select coalesce((select rol in ('admin','empleado') from perfiles where id = auth.uid()), false) $$;

create or replace function public.mi_nombre() returns text
language sql stable security definer set search_path = public as
$$ select coalesce(nullif(nombre,''), email) from perfiles where id = auth.uid() $$;

create or replace function public._req_activo() returns void
language plpgsql security definer set search_path = public as
$$ begin if not es_activo() then raise exception 'Tu usuario no está habilitado. Pedile al administrador que te apruebe.'; end if; end $$;

create or replace function public._req_admin() returns void
language plpgsql security definer set search_path = public as
$$ begin if not es_admin() then raise exception 'Solo el administrador puede hacer esto.'; end if; end $$;

create or replace function public._mi_caja() returns uuid
language plpgsql security definer set search_path = public as
$$ declare c uuid; begin
  select id into c from cajas where usuario = auth.uid() and cierre is null;
  if c is null then raise exception 'Primero abrí tu caja.'; end if;
  return c;
end $$;

-- Primer usuario registrado = administrador; los demás quedan pendientes.
create or replace function public.nuevo_usuario() returns trigger
language plpgsql security definer set search_path = public as
$$ begin
  insert into perfiles(id, nombre, email, rol)
  values (new.id, coalesce(new.raw_user_meta_data->>'nombre',''), new.email,
          case when not exists (select 1 from perfiles where rol = 'admin') then 'admin' else 'pendiente' end)
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.nuevo_usuario();

-- ---------- Seguridad de filas (solo lectura directa) ----------
alter table public.perfiles enable row level security;
alter table public.config enable row level security;
alter table public.productos enable row level security;
alter table public.costos enable row level security;
alter table public.clientes enable row level security;
alter table public.cajas enable row level security;
alter table public.ventas enable row level security;
alter table public.venta_costos enable row level security;
alter table public.movimientos enable row level security;
alter table public.cuenta enable row level security;
alter table public.garantias enable row level security;

drop policy if exists p_sel on public.perfiles;      create policy p_sel on public.perfiles for select to authenticated using (id = auth.uid() or es_activo());
drop policy if exists p_sel on public.config;        create policy p_sel on public.config for select to authenticated using (true);
drop policy if exists p_sel on public.productos;     create policy p_sel on public.productos for select to authenticated using (es_activo());
drop policy if exists p_sel on public.costos;        create policy p_sel on public.costos for select to authenticated using (es_admin());
drop policy if exists p_sel on public.clientes;      create policy p_sel on public.clientes for select to authenticated using (es_activo());
drop policy if exists p_sel on public.cajas;         create policy p_sel on public.cajas for select to authenticated using (usuario = auth.uid() or es_admin());
drop policy if exists p_sel on public.ventas;        create policy p_sel on public.ventas for select to authenticated using (es_activo());
drop policy if exists p_sel on public.venta_costos;  create policy p_sel on public.venta_costos for select to authenticated using (es_admin());
drop policy if exists p_sel on public.movimientos;   create policy p_sel on public.movimientos for select to authenticated using (es_activo());
drop policy if exists p_sel on public.cuenta;        create policy p_sel on public.cuenta for select to authenticated using (es_activo());
drop policy if exists p_sel on public.garantias;     create policy p_sel on public.garantias for select to authenticated using (es_activo());

revoke all on all tables in schema public from anon;
grant usage on schema public to authenticated;
grant select on all tables in schema public to authenticated;

-- ---------- Funciones de negocio ----------
create or replace function public._mov(p productos, tipo text, cant int, ref text) returns void
language sql security definer set search_path = public as
$$ insert into movimientos(producto_id, sku, nombre, tipo, cantidad, stock_resultante, referencia, usuario, usuario_nombre)
   values (p.id, p.sku, p.nombre, tipo, cant, p.stock, ref, auth.uid(), mi_nombre()) $$;

create or replace function public._env(tipo text, cant int, ref text) returns void
language plpgsql security definer set search_path = public as
$$ declare saldo int; begin
  if cant = 0 then return; end if;
  if tipo = 'chica' then update config set envases_chica = envases_chica + cant returning envases_chica into saldo;
  else update config set envases_grande = envases_grande + cant returning envases_grande into saldo; end if;
  insert into movimientos(sku, nombre, tipo, cantidad, stock_resultante, referencia, usuario, usuario_nombre)
  values (case when tipo='chica' then 'ENV-CH' else 'ENV-GR' end,
          case when tipo='chica' then 'Envases vacíos chicos' else 'Envases vacíos grandes' end,
          'envase', cant, saldo, ref, auth.uid(), mi_nombre());
end $$;

-- Productos (admin)
create or replace function public.guardar_producto(d jsonb) returns uuid
language plpgsql security definer set search_path = public as
$$ declare p productos; nuevo int; viejo int; pid uuid := nullif(d->>'id','')::uuid; begin
  perform _req_admin();
  nuevo := coalesce((d->>'stock')::int, 0);
  if pid is null then
    insert into productos(sku, nombre, categoria, precio, stock, minimo, promo_cant, promo_precio, promo_grupo, envase)
    values (upper(trim(d->>'sku')), trim(d->>'nombre'), coalesce(nullif(trim(d->>'categoria'),''),'General'),
            coalesce((d->>'precio')::bigint,0), nuevo, coalesce((d->>'minimo')::int,0),
            coalesce((d->>'promo_cant')::int,0), coalesce((d->>'promo_precio')::bigint,0),
            nullif(trim(coalesce(d->>'promo_grupo','')),''), coalesce(d->>'envase',''))
    returning * into p;
    if nuevo <> 0 then perform _mov(p, 'alta', nuevo, 'Nuevo producto'); end if;
  else
    select * into p from productos where id = pid for update;
    if not found then raise exception 'Producto no encontrado'; end if;
    viejo := p.stock;
    update productos set sku = upper(trim(d->>'sku')), nombre = trim(d->>'nombre'),
      categoria = coalesce(nullif(trim(d->>'categoria'),''),'General'), precio = coalesce((d->>'precio')::bigint,0),
      stock = case when d ? 'stock' then nuevo else stock end, minimo = coalesce((d->>'minimo')::int,0), promo_cant = coalesce((d->>'promo_cant')::int,0),
      promo_precio = coalesce((d->>'promo_precio')::bigint,0), promo_grupo = nullif(trim(coalesce(d->>'promo_grupo','')),''),
      envase = coalesce(d->>'envase','')
    where id = pid returning * into p;
    if d ? 'stock' and nuevo <> viejo then perform _mov(p, 'ajuste', nuevo - viejo, 'Corrección manual'); end if;
  end if;
  insert into costos(producto_id, costo) values (p.id, coalesce((d->>'costo')::bigint,0))
  on conflict (producto_id) do update set costo = excluded.costo;
  return p.id;
end $$;

create or replace function public.ajustar_stock(pid uuid, nuevo int, motivo text) returns void
language plpgsql security definer set search_path = public as
$$ declare p productos; dif int; begin
  perform _req_admin();
  select * into p from productos where id = pid for update;
  dif := nuevo - p.stock;
  if dif = 0 then return; end if;
  update productos set stock = nuevo where id = pid returning * into p;
  perform _mov(p, 'ajuste', dif, coalesce(nullif(motivo,''),'Corrección manual'));
end $$;

create or replace function public.eliminar_producto(pid uuid) returns void
language plpgsql security definer set search_path = public as
$$ declare p productos; q int; begin
  perform _req_admin();
  select * into p from productos where id = pid for update;
  q := p.stock;
  update productos set activo = false, stock = 0, sku = sku || '-BAJA-' || left(id::text, 4) where id = pid returning * into p;
  if q <> 0 then perform _mov(p, 'baja', -q, 'Producto eliminado'); end if;
end $$;

create or replace function public.reponer(pid uuid, cant int, costo_nuevo bigint, ref text) returns void
language plpgsql security definer set search_path = public as
$$ declare p productos; begin
  perform _req_activo();
  if cant is null or cant < 1 then raise exception 'La cantidad debe ser mayor a cero'; end if;
  update productos set stock = stock + cant where id = pid and activo returning * into p;
  if not found then raise exception 'Producto no encontrado'; end if;
  if costo_nuevo is not null and es_admin() then
    insert into costos(producto_id, costo) values (pid, costo_nuevo) on conflict (producto_id) do update set costo = excluded.costo;
  end if;
  perform _mov(p, 'repo', cant, coalesce(nullif(ref,''),'Reposición'));
end $$;

-- Clientes
create or replace function public.guardar_cliente(d jsonb) returns uuid
language plpgsql security definer set search_path = public as
$$ declare cid uuid := nullif(d->>'id','')::uuid; lim bigint; begin
  perform _req_activo();
  if coalesce(trim(d->>'nombre'),'') = '' then raise exception 'Falta el nombre del cliente'; end if;
  if cid is null then
    lim := case when es_admin() and d ? 'limite' then coalesce((d->>'limite')::bigint,0) else (select limite_defecto from config) end;
    insert into clientes(nombre, doc, tel, limite, nota, creado_por)
    values (trim(d->>'nombre'), coalesce(d->>'doc',''), coalesce(d->>'tel',''), lim, coalesce(d->>'nota',''), mi_nombre())
    returning id into cid;
  else
    perform _req_admin();
    update clientes set nombre = trim(d->>'nombre'), doc = coalesce(d->>'doc',''), tel = coalesce(d->>'tel',''),
      limite = coalesce((d->>'limite')::bigint,0), nota = coalesce(d->>'nota',''),
      compromiso = case when d ? 'compromiso' then nullif(d->>'compromiso','')::date else compromiso end
    where id = cid;
  end if;
  return cid;
end $$;

create or replace function public.saldo_cliente(cid uuid) returns bigint
language sql stable security definer set search_path = public as
$$ select coalesce(sum(case when tipo = 'cargo' then monto else -monto end), 0) from cuenta where cliente_id = cid $$;

create or replace function public.eliminar_cliente(cid uuid) returns void
language plpgsql security definer set search_path = public as
$$ begin
  perform _req_admin();
  if saldo_cliente(cid) <> 0 then raise exception 'No se puede eliminar un cliente con saldo pendiente'; end if;
  update clientes set activo = false where id = cid;
end $$;

-- Caja
create or replace function public.abrir_caja(monto bigint) returns uuid
language plpgsql security definer set search_path = public as
$$ declare c uuid; begin
  perform _req_activo();
  if exists (select 1 from cajas where usuario = auth.uid() and cierre is null) then raise exception 'Ya tenés una caja abierta'; end if;
  insert into cajas(usuario, usuario_nombre, monto_inicial) values (auth.uid(), mi_nombre(), greatest(coalesce(monto,0),0)) returning id into c;
  return c;
end $$;

create or replace function public.resumen_caja(cid uuid) returns jsonb
language plpgsql stable security definer set search_path = public as
$$ declare c cajas; r jsonb; ef bigint; otros jsonb; cob bigint; cobotros bigint; dev bigint; begin
  select * into c from cajas where id = cid;
  if not found or (c.usuario <> auth.uid() and not es_admin()) then raise exception 'Caja no encontrada'; end if;
  select coalesce(sum(total),0) into ef from ventas where caja_id = cid and not anulada and metodo = 'efectivo';
  select coalesce(jsonb_object_agg(metodo, t), '{}'::jsonb) into otros
    from (select metodo, sum(total) t from ventas where caja_id = cid and not anulada group by metodo) x;
  select coalesce(sum(monto),0) into cob from cuenta where caja_id = cid and tipo = 'pago' and metodo = 'efectivo';
  select coalesce(sum(monto),0) into cobotros from cuenta where caja_id = cid and tipo = 'pago' and metodo <> 'efectivo';
  select coalesce(sum(monto),0) into dev from garantias where devuelta_caja = cid and estado = 'devuelta';
  r := jsonb_build_object('inicial', c.monto_inicial, 'ventas_efectivo', ef, 'por_metodo', otros,
        'cobros_efectivo', cob, 'cobros_otros', cobotros, 'garantias_devueltas', dev,
        'esperado', c.monto_inicial + ef + cob - dev,
        'ventas', (select count(*) from ventas where caja_id = cid and not anulada));
  return r;
end $$;

create or replace function public.cerrar_caja(contado bigint, nota text) returns jsonb
language plpgsql security definer set search_path = public as
$$ declare cid uuid; esp bigint; r jsonb; begin
  perform _req_activo();
  cid := _mi_caja();
  r := resumen_caja(cid);
  esp := (r->>'esperado')::bigint;
  update cajas set cierre = now(), esperado = esp, contado = coalesce(cerrar_caja.contado,0),
    diferencia = coalesce(cerrar_caja.contado,0) - esp, nota = cerrar_caja.nota where id = cid;
  return r || jsonb_build_object('contado', contado, 'diferencia', coalesce(contado,0) - esp);
end $$;

-- Venta
create or replace function public.registrar_venta(v jsonb) returns jsonb
language plpgsql security definer set search_path = public as
$$ declare
  cid uuid; it jsonb; p productos; q int; items jsonb := '[]'::jsonb;
  sub bigint := 0; promo_tot bigint := 0; costo_tot bigint := 0;
  n_ch int := 0; n_gr int := 0; t_ch int; t_gr int;
  gar bigint := 0; gnom text; tot bigint; rec bigint; met text := v->>'metodo';
  cli clientes; vid uuid; vnum bigint; saldo bigint; mix bigint;
  pool int := 0; pool_val bigint := 0; ptrios int; disc bigint := 0; comp date;
begin
  perform _req_activo();
  cid := _mi_caja();
  if met not in ('efectivo','transferencia','tarjeta','qr','credito') then raise exception 'Método de pago inválido'; end if;
  if jsonb_array_length(coalesce(v->'items','[]'::jsonb)) = 0 then raise exception 'El carrito está vacío'; end if;
  select promo_mix_precio into mix from config;
  if nullif(v->>'mix_precio','') is not null then mix := (v->>'mix_precio')::bigint; end if;

  for it in select * from jsonb_array_elements(v->'items') loop
    q := (it->>'qty')::int;
    if q is null or q < 1 then raise exception 'Cantidad inválida'; end if;
    select * into p from productos where id = (it->>'pid')::uuid and activo for update;
    if not found then raise exception 'Un producto del carrito ya no existe'; end if;
    if q > p.stock then raise exception 'Stock insuficiente de %: quedan %', p.nombre, p.stock; end if;
    sub := sub + q * p.precio;
    costo_tot := costo_tot + q * coalesce((select costo from costos where producto_id = p.id), 0);
    -- promoción del mismo producto
    if p.promo_cant > 1 and p.promo_precio > 0 then
      disc := disc + greatest(0, (q / p.promo_cant) * (p.promo_cant * p.precio - p.promo_precio));
      if p.promo_grupo is not null then
        pool := pool + (q % p.promo_cant);
        pool_val := pool_val + (q % p.promo_cant) * p.precio;
      end if;
    end if;
    if p.envase = 'chica' then n_ch := n_ch + q; elsif p.envase = 'grande' then n_gr := n_gr + q; end if;
    items := items || jsonb_build_object('pid', p.id, 'sku', p.sku, 'nombre', p.nombre, 'qty', q, 'precio', p.precio, 'envase', p.envase);
  end loop;

  -- tríos mezclados del grupo de promoción (ej.: Brahmita + Pilsen chica)
  if pool >= 3 and mix > 0 then
    ptrios := pool / 3;
    disc := disc + greatest(0, ptrios * 3 * (pool_val / pool) - ptrios * mix);
  end if;

  -- envases y garantía
  t_ch := least(greatest(coalesce((v->>'trae_chica')::int, n_ch), 0), n_ch);
  t_gr := least(greatest(coalesce((v->>'trae_grande')::int, n_gr), 0), n_gr);
  if (n_ch - t_ch) + (n_gr - t_gr) > 0 then
    gar := greatest(coalesce((v->>'garantia')::bigint, 0), 0);
    gnom := nullif(trim(coalesce(v->>'garantia_nombre','')), '');
  end if;

  tot := sub - disc + gar;

  if met = 'credito' then
    select * into cli from clientes where id = nullif(v->>'cliente_id','')::uuid and activo;
    if not found then raise exception 'Elegí el cliente para la venta a crédito'; end if;
    saldo := saldo_cliente(cli.id);
    if cli.limite > 0 and saldo + tot > cli.limite then
      raise exception 'Supera el límite de crédito de % (saldo %, límite %)', cli.nombre, saldo, cli.limite;
    end if;
    comp := nullif(v->>'compromiso','')::date;
  elsif nullif(v->>'cliente_id','') is not null then
    select * into cli from clientes where id = (v->>'cliente_id')::uuid;
  end if;
  if gar > 0 or (n_ch - t_ch) + (n_gr - t_gr) > 0 then
    gnom := coalesce(gnom, cli.nombre);
    if gnom is null then raise exception 'Indicá a nombre de quién queda la garantía de envases'; end if;
  end if;

  if met = 'efectivo' then
    rec := coalesce(nullif(v->>'recibido','')::bigint, tot);
    if rec < tot then raise exception 'El monto recibido es menor al total'; end if;
  end if;

  insert into ventas(usuario, usuario_nombre, caja_id, cliente_id, cliente_nombre, metodo, items, subtotal, descuento, garantia, total,
                     recibido, vuelto, compromiso, trae_chica, trae_grande)
  values (auth.uid(), mi_nombre(), cid, cli.id, cli.nombre, met, items, sub, disc, gar, tot,
          rec, case when rec is null then null else rec - tot end, comp, t_ch, t_gr)
  returning id, numero into vid, vnum;
  insert into venta_costos(venta_id, costo) values (vid, costo_tot);

  for it in select * from jsonb_array_elements(items) loop
    update productos set stock = stock - (it->>'qty')::int where id = (it->>'pid')::uuid returning * into p;
    perform _mov(p, 'venta', -(it->>'qty')::int, 'Venta N° ' || vnum);
  end loop;

  if met = 'credito' then
    insert into cuenta(cliente_id, tipo, monto, metodo, referencia, venta_id, compromiso, usuario, usuario_nombre, caja_id)
    values (cli.id, 'cargo', tot, 'credito', 'Venta N° ' || vnum, vid, comp, auth.uid(), mi_nombre(), cid);
    if comp is not null then update clientes set compromiso = comp where id = cli.id; end if;
  end if;

  if (n_ch - t_ch) + (n_gr - t_gr) > 0 then
    insert into garantias(venta_id, cliente_id, nombre, envases_chica, envases_grande, monto, metodo, usuario, usuario_nombre, caja_id)
    values (vid, cli.id, gnom, n_ch - t_ch, n_gr - t_gr, gar, met, auth.uid(), mi_nombre(), cid);
  end if;
  perform _env('chica', t_ch, 'Venta N° ' || vnum || ' (cliente trajo envases)');
  perform _env('grande', t_gr, 'Venta N° ' || vnum || ' (cliente trajo envases)');

  return jsonb_build_object('id', vid, 'numero', vnum, 'total', tot, 'descuento', disc, 'garantia', gar,
                            'vuelto', case when rec is null then null else rec - tot end);
end $$;

create or replace function public.anular_venta(vid uuid) returns void
language plpgsql security definer set search_path = public as
$$ declare s ventas; it jsonb; p productos; begin
  perform _req_admin();
  select * into s from ventas where id = vid for update;
  if not found or s.anulada then raise exception 'La venta no existe o ya está anulada'; end if;
  update ventas set anulada = true, anulada_por = mi_nombre(), anulada_fecha = now() where id = vid;
  for it in select * from jsonb_array_elements(s.items) loop
    update productos set stock = stock + (it->>'qty')::int where id = (it->>'pid')::uuid returning * into p;
    if found then perform _mov(p, 'anul', (it->>'qty')::int, 'Anula venta N° ' || s.numero); end if;
  end loop;
  if s.metodo = 'credito' and s.cliente_id is not null then
    insert into cuenta(cliente_id, tipo, monto, metodo, referencia, venta_id, usuario, usuario_nombre)
    values (s.cliente_id, 'anul', s.total, 'credito', 'Anulación venta N° ' || s.numero, vid, auth.uid(), mi_nombre());
  end if;
  update garantias set estado = 'anulada' where venta_id = vid and estado = 'pendiente';
  perform _env('chica', -s.trae_chica, 'Anula venta N° ' || s.numero);
  perform _env('grande', -s.trae_grande, 'Anula venta N° ' || s.numero);
end $$;

-- Cobros de crédito
create or replace function public.registrar_pago(cid uuid, monto bigint, metodo text, ref text, compromiso date) returns bigint
language plpgsql security definer set search_path = public as
$$ declare caja uuid; saldo bigint; begin
  perform _req_activo();
  caja := _mi_caja();
  saldo := saldo_cliente(cid);
  if monto is null or monto <= 0 then raise exception 'Ingresá un monto mayor a cero'; end if;
  if monto > saldo then raise exception 'El monto supera la deuda (%)', saldo; end if;
  if metodo not in ('efectivo','transferencia','tarjeta','qr') then raise exception 'Forma de pago inválida'; end if;
  insert into cuenta(cliente_id, tipo, monto, metodo, referencia, usuario, usuario_nombre, caja_id)
  values (cid, 'pago', monto, metodo, coalesce(nullif(ref,''),'Pago a cuenta'), auth.uid(), mi_nombre(), caja);
  update clientes set compromiso = case when saldo - monto <= 0 then null else coalesce(registrar_pago.compromiso, clientes.compromiso) end where id = cid;
  return saldo - monto;
end $$;

-- Garantías de envases
create or replace function public.devolver_garantia(gid uuid) returns void
language plpgsql security definer set search_path = public as
$$ declare g garantias; caja uuid; begin
  perform _req_activo();
  caja := _mi_caja();
  select * into g from garantias where id = gid for update;
  if not found or g.estado <> 'pendiente' then raise exception 'La garantía no está pendiente'; end if;
  update garantias set estado = 'devuelta', devuelta_fecha = now(), devuelta_por = mi_nombre(), devuelta_caja = caja where id = gid;
  perform _env('chica', g.envases_chica, 'Devolución de garantía · ' || g.nombre);
  perform _env('grande', g.envases_grande, 'Devolución de garantía · ' || g.nombre);
end $$;

create or replace function public.ajustar_envases(tipo text, cant int, ref text) returns void
language plpgsql security definer set search_path = public as
$$ begin
  perform _req_admin();
  if tipo not in ('chica','grande') then raise exception 'Tipo de envase inválido'; end if;
  perform _env(tipo, cant, coalesce(nullif(ref,''), 'Ajuste de envases'));
end $$;

-- Usuarios y configuración (admin)
create or replace function public.cambiar_rol(uid uuid, nuevo text) returns void
language plpgsql security definer set search_path = public as
$$ begin
  perform _req_admin();
  if nuevo not in ('admin','empleado','pendiente','inactivo') then raise exception 'Rol inválido'; end if;
  if uid = auth.uid() and nuevo <> 'admin' and (select count(*) from perfiles where rol = 'admin') <= 1 then
    raise exception 'Sos el único administrador: no podés quitarte el rol';
  end if;
  update perfiles set rol = nuevo where id = uid;
end $$;

create or replace function public.renombrar_usuario(uid uuid, nombre text) returns void
language plpgsql security definer set search_path = public as
$$ begin
  if uid <> auth.uid() then perform _req_admin(); end if;
  update perfiles set nombre = trim(renombrar_usuario.nombre) where id = uid;
end $$;

create or replace function public.guardar_config(d jsonb) returns void
language plpgsql security definer set search_path = public as
$$ begin
  perform _req_admin();
  update config set negocio = coalesce(nullif(trim(d->>'negocio'),''), negocio),
    limite_defecto = coalesce((d->>'limite_defecto')::bigint, limite_defecto),
    promo_mix_precio = coalesce((d->>'promo_mix_precio')::bigint, promo_mix_precio)
  where id = 1;
end $$;

revoke execute on all functions in schema public from anon, public;
grant execute on all functions in schema public to authenticated;

-- ---------- Tiempo real (para que todos los celulares se actualicen) ----------
do $$ declare t text; begin
  foreach t in array array['productos','clientes','ventas','cuenta','garantias','cajas','config','perfiles','movimientos'] loop
    begin execute format('alter publication supabase_realtime add table public.%I', t);
    exception when duplicate_object then null; end;
  end loop;
end $$;

-- ---------- Catálogo inicial (stock en 0: cargalo con "Reponer") ----------
insert into public.productos(sku, nombre, categoria, precio, minimo, promo_cant, promo_precio, promo_grupo, envase) values
 ('HEL-CH','Helado vaso chico','Helados',5000,5,0,0,null,''),
 ('HEL-ME','Helado vaso mediano','Helados',10000,5,0,0,null,''),
 ('HEL-GR','Helado vaso grande','Helados',20000,5,0,0,null,''),
 ('BOT-BRA','Brahmita','Cerveza botellita',4000,12,3,10000,'botellitas','chica'),
 ('BOT-PIL','Pilsen chica','Cerveza botellita',4000,12,3,12000,'botellitas','chica'),
 ('GR-BRA','Brahma grande','Cerveza grande',10000,6,0,0,null,'grande'),
 ('GR-PIL','Pilsen grande','Cerveza grande',10000,6,0,0,null,'grande'),
 ('GR-BUD','Bud 66 grande','Cerveza grande',15000,6,0,0,null,'grande'),
 ('GR-MUN','Munich Ultra grande','Cerveza grande',10000,6,0,0,null,'grande'),
 ('LAT-PIL-C','Pilsen lata corta','Cerveza lata',5000,6,0,0,null,''),
 ('LAT-PIL-L','Pilsen lata larga','Cerveza lata',6000,6,0,0,null,''),
 ('LAT-BRA-C','Brahma lata corta','Cerveza lata',5000,6,0,0,null,''),
 ('LAT-SKO-C','Skol lata corta','Cerveza lata',5000,6,0,0,null,''),
 ('LAT-MIC-C','Michelob Ultra lata corta','Cerveza lata',5000,6,0,0,null,''),
 ('LAT-BUD','Bud 66 lata','Cerveza lata',6000,6,0,0,null,''),
 ('LAT-BRU','Brahma Ultra lata','Cerveza lata',4000,6,0,0,null,''),
 ('LAT-SUB','Sub Zero lata','Cerveza lata',4000,6,0,0,null,'')
on conflict (sku) do nothing;
insert into public.costos(producto_id, costo) select id, 0 from public.productos on conflict do nothing;
