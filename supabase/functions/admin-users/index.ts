// admin-users: the only place accounts are created.
// - bootstrap: creates the shop owner's account, only while no owner exists.
// - create:    owner creates a worker or page-owner account.
// - password:  owner sets a new password for an account.
// - active:    owner turns an account on or off.
import { createClient } from "jsr:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const DOMAIN = "users.meem-orders.app";

function out(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json" },
  });
}
function clean(s: unknown, max = 80) {
  return typeof s === "string" ? s.trim().slice(0, max) : "";
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return out({ error: "POST فقط" }, 405);

  const admin = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    { auth: { persistSession: false } },
  );

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return out({ error: "طلب غير صالح" }, 400);
  }
  const action = clean(body.action, 20);

  async function makeUser(role: string) {
    const username = clean(body.username, 40).toLowerCase();
    const password = typeof body.password === "string" ? body.password : "";
    const name = clean(body.name);
    if (!/^[a-z0-9_.-]{3,40}$/.test(username)) {
      return out({ error: "اسم الدخول: 3 أحرف إنجليزية أو أرقام على الأقل، بلا مسافات" }, 400);
    }
    if (password.length < 6) return out({ error: "كلمة المرور 6 أحرف على الأقل" }, 400);
    if (!name) return out({ error: "اكتب الاسم" }, 400);
    const { data: taken } = await admin.from("profiles").select("id").eq("username", username).maybeSingle();
    if (taken) return out({ error: "اسم الدخول مستعمل" }, 400);

    const { data, error } = await admin.auth.admin.createUser({
      email: `${username}@${DOMAIN}`,
      password,
      email_confirm: true,
    });
    if (error || !data.user) return out({ error: "تعذر إنشاء الحساب: " + (error?.message ?? "") }, 400);
    const { error: pErr } = await admin.from("profiles").insert({
      id: data.user.id,
      role,
      name,
      username,
      phone: clean(body.phone, 30) || null,
      page_name: role === "page" ? clean(body.page_name) || name : null,
    });
    if (pErr) {
      await admin.auth.admin.deleteUser(data.user.id);
      return out({ error: "تعذر حفظ الحساب: " + pErr.message }, 400);
    }
    return out({ ok: true, id: data.user.id });
  }

  if (action === "bootstrap") {
    const { count } = await admin.from("profiles").select("id", { count: "exact", head: true }).eq("role", "owner");
    if ((count ?? 0) > 0) return out({ error: "حساب المالك موجود مسبقاً" }, 403);
    return await makeUser("owner");
  }

  // every other action needs the signed-in owner
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  const { data: who } = await admin.auth.getUser(token);
  if (!who?.user) return out({ error: "سجّل الدخول أولاً" }, 401);
  const { data: me } = await admin.from("profiles").select("role, active").eq("id", who.user.id).maybeSingle();
  if (!me || me.role !== "owner" || !me.active) return out({ error: "للمالك فقط" }, 403);

  if (action === "create") {
    const role = clean(body.role, 10);
    if (role !== "worker" && role !== "page") return out({ error: "نوع الحساب غير صالح" }, 400);
    return await makeUser(role);
  }

  const id = clean(body.id, 40);
  if (!id) return out({ error: "الحساب غير محدد" }, 400);
  const { data: target } = await admin.from("profiles").select("role").eq("id", id).maybeSingle();
  if (!target) return out({ error: "الحساب غير موجود" }, 404);
  if (target.role === "owner" && id !== who.user.id) return out({ error: "غير مسموح" }, 403);

  if (action === "password") {
    const password = typeof body.password === "string" ? body.password : "";
    if (password.length < 6) return out({ error: "كلمة المرور 6 أحرف على الأقل" }, 400);
    const { error } = await admin.auth.admin.updateUserById(id, { password });
    if (error) return out({ error: error.message }, 400);
    return out({ ok: true });
  }

  if (action === "active") {
    if (target.role === "owner") return out({ error: "لا يمكن إيقاف حساب المالك" }, 400);
    const active = body.active === true;
    const { error } = await admin.from("profiles").update({ active }).eq("id", id);
    if (error) return out({ error: error.message }, 400);
    await admin.auth.admin.updateUserById(id, { ban_duration: active ? "none" : "876000h" });
    return out({ ok: true });
  }

  return out({ error: "إجراء غير معروف" }, 400);
});
