-- Aturan perbaikan (c) submit_report: "satu bulan sebelumnya" = arsip terbaru yang PERNAH AKTIF.
-- Bulan yang hanya disiapkan admin (status 'arsip', activated_at kosong) sebelumnya ikut dihitung
-- sebagai arsip terbaru, sehingga bulan lalu yang sebenarnya terkunci untuk perbaikan oleh bagian.
-- Idempoten: create or replace (hak EXECUTE tetap).
create or replace function public.submit_report(
  p_cycle_id      uuid,
  p_department_id uuid,
  p_access_code   text,
  p_payload       jsonb
) returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_cycle   public.monthly_cycles;
  v_dept    public.departments;
  v_block   public.monthly_cycles;
  v_sent    boolean;
  v_today   date := (now() at time zone 'Asia/Jakarta')::date;
  v_report  uuid;
  v_prog    jsonb;
  v_eval    jsonb;
  v_i       int := 0;
begin
  select * into v_cycle from public.monthly_cycles where id = p_cycle_id;
  if not found then
    raise exception 'Periode laporan tidak ditemukan';
  end if;

  select * into v_dept from public.departments where id = p_department_id and is_active;
  if not found then
    raise exception 'Bagian tidak ditemukan';
  end if;

  if not public.is_admin() and public.department_from_token(p_access_code) is distinct from p_department_id then
    if length(coalesce(p_access_code, '')) >= 40 then
      raise exception 'Sesi bagian berakhir. Silakan masuk lagi.' using errcode = '28000';
    end if;
    if v_dept.access_code_hash is null
       or extensions.crypt(upper(btrim(coalesce(p_access_code, ''))), v_dept.access_code_hash) <> v_dept.access_code_hash then
      raise exception 'Kode akses bagian tidak sesuai' using errcode = '28000';
    end if;
  end if;

  if not public.is_admin() then
    -- a. Input ditutup admin, atau baru dibuka pada tanggal buka (bawaan tanggal 20 Hijriah).
    if v_cycle.input_closed_at is not null then
      raise exception 'Input laporan bulan % % H sedang ditutup admin. Hubungi admin Sektor Guru KMI.',
        public.hijri_month_name(v_cycle.hijri_month), v_cycle.hijri_year;
    end if;
    if v_cycle.input_open_date > v_today then
      raise exception 'Input laporan bulan % % H baru dibuka %. Sebelum itu laporan belum bisa dikirim.',
        public.hijri_month_name(v_cycle.hijri_month), v_cycle.hijri_year, public.format_tanggal_id(v_cycle.input_open_date);
    end if;

    -- b. Berurutan: laporan bulan sebelumnya yang sudah dibuka harus terkirim dulu.
    select c.* into v_block
      from public.monthly_reports r
      join public.monthly_cycles c on c.id = r.cycle_id
     where r.department_id = p_department_id
       and r.submitted_at is null
       and c.input_open_date <= v_today
       and c.input_closed_at is null
       and (c.hijri_year * 12 + c.hijri_month) < (v_cycle.hijri_year * 12 + v_cycle.hijri_month)
     order by c.hijri_year, c.hijri_month
     limit 1;
    if found then
      raise exception 'Laporan bulan % % H belum dikirim. Selesaikan laporan itu dulu, baru laporan bulan % % H.',
        public.hijri_month_name(v_block.hijri_month), v_block.hijri_year,
        public.hijri_month_name(v_cycle.hijri_month), v_cycle.hijri_year;
    end if;

    -- c. Perbaikan laporan yang sudah terkirim hanya untuk bulan aktif dan satu bulan sebelumnya.
    --    Laporan susulan yang belum pernah dikirim tetap diterima (tercatat terlambat).
    select r.submitted_at is not null into v_sent
      from public.monthly_reports r
     where r.cycle_id = p_cycle_id and r.department_id = p_department_id;
    if coalesce(v_sent, false)
       and v_cycle.status <> 'aktif'
       and v_cycle.start_date < (select max(c.start_date) from public.monthly_cycles c where c.status = 'arsip' and c.activated_at is not null) then
      raise exception 'Laporan bulan % % H sudah ditutup. Hubungi admin Sektor Guru KMI untuk perbaikan.',
        public.hijri_month_name(v_cycle.hijri_month), v_cycle.hijri_year;
    end if;
  end if;

  if coalesce((p_payload ->> 'pernyataan_inovatif')::boolean, false) is not true then
    raise exception 'Pernyataan hasil usaha inovatif (bukan rutinitas) wajib dicentang';
  end if;
  if jsonb_array_length(coalesce(p_payload -> 'hasil_usaha', '[]')) = 0 then
    raise exception 'Hasil usaha wajib diisi';
  end if;
  if jsonb_array_length(coalesce(p_payload -> 'programs', '[]')) = 0 then
    raise exception 'Program kerja satu bulan ke depan wajib diisi';
  end if;

  -- Evaluasi program bulan lalu (opsional): hanya butir dengan status sah.
  v_eval := coalesce(p_payload -> 'evaluasi_program', '[]'::jsonb);
  if jsonb_typeof(v_eval) <> 'array' then
    v_eval := '[]'::jsonb;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'judul',    left(btrim(e ->> 'judul'), 300),
           'kategori', case when e ->> 'kategori' in ('unggulan', 'inovasi', 'tindak_lanjut', 'reguler') then e ->> 'kategori' else 'reguler' end,
           'target',   nullif(left(btrim(coalesce(e ->> 'target', '')), 300), ''),
           'status',   e ->> 'status',
           'catatan',  nullif(left(btrim(coalesce(e ->> 'catatan', '')), 1000), ''))), '[]'::jsonb)
    into v_eval
    from jsonb_array_elements(v_eval) e
   where jsonb_typeof(e) = 'object'
     and coalesce(btrim(e ->> 'judul'), '') <> ''
     and e ->> 'status' in ('terlaksana', 'sebagian', 'belum');

  insert into public.monthly_reports as r
    (cycle_id, department_id, status, sekretaris_nama, ketua_nama, pembimbing_nama,
     hasil_usaha, kendala, solusi, evaluasi_program, pernyataan_inovatif, submitted_at, pembimbing_approved_at)
  values
    (p_cycle_id, p_department_id, 'terkirim',
     p_payload ->> 'sekretaris_nama', p_payload ->> 'ketua_nama', p_payload ->> 'pembimbing_nama',
     array(select jsonb_array_elements_text(p_payload -> 'hasil_usaha')),
     coalesce(p_payload -> 'kendala', '[]'::jsonb),
     array(select jsonb_array_elements_text(coalesce(p_payload -> 'solusi', '[]'::jsonb))),
     v_eval, true, now(), now())
  on conflict (cycle_id, department_id) do update set
     status                 = 'terkirim',
     sekretaris_nama        = excluded.sekretaris_nama,
     ketua_nama             = excluded.ketua_nama,
     pembimbing_nama        = excluded.pembimbing_nama,
     hasil_usaha            = excluded.hasil_usaha,
     kendala                = excluded.kendala,
     solusi                 = excluded.solusi,
     evaluasi_program       = excluded.evaluasi_program,
     pernyataan_inovatif    = true,
     submitted_at           = coalesce(r.submitted_at, now()),          -- waktu kirim pertama dipertahankan
     pembimbing_approved_at = coalesce(r.pembimbing_approved_at, now()),  -- softfile = sudah disetujui pembimbing
     -- Revisi oleh admin atas laporan yang sudah dikirim bagian dicatat waktunya.
     direvisi_admin_at      = case when public.is_admin() and r.submitted_at is not null and not r.softfile_manual
                                   then now() else r.direvisi_admin_at end,
     softfile_manual        = false
  returning id into v_report;

  delete from public.priority_programs where report_id = v_report;
  for v_prog in select * from jsonb_array_elements(p_payload -> 'programs') loop
    v_i := v_i + 1;
    insert into public.priority_programs (report_id, urutan, judul, kategori, target)
    values (v_report, v_i, trim(v_prog ->> 'judul'),
            coalesce(nullif(v_prog ->> 'kategori', ''), 'reguler')::public.program_category,
            nullif(trim(coalesce(v_prog ->> 'target', '')), ''));
  end loop;

  -- Lengkapi data pejabat bagian bila masih kosong
  update public.departments set
    sekretaris_nama = coalesce(sekretaris_nama, nullif(p_payload ->> 'sekretaris_nama', '')),
    ketua_nama      = coalesce(ketua_nama,      nullif(p_payload ->> 'ketua_nama', '')),
    pembimbing_nama = coalesce(pembimbing_nama, nullif(p_payload ->> 'pembimbing_nama', ''))
  where id = p_department_id;

  return v_report;
end;
$$;
