export const extraKinds = { agency: "Агентские", other: "Прочие доплаты" };
export const extraFields = "payment_id,recipient_id,recipient_type,recipient_name,recipient_client_id,kind,paid_on,note,amount";
export const embeddedExtras = "project_extras(" + extraFields + "),extra_count:project_extras(count)";
const rubles = new Intl.NumberFormat("ru-RU", { style: "currency", currency: "RUB", minimumFractionDigits: 0, maximumFractionDigits: 2 });
export const formatExtra = n => rubles.format(n);

// Сверяем в целых копейках, не округляем введённые доли.
export function cents(value) {
  const match = /^(\d{1,12})(?:\.(\d{1,2}))?$/.exec(String(value));
  return match ? Number(match[1]) * 100 + Number((match[2] || "").padEnd(2, "0")) : 0;
}

export function splitEvenly(amount, parts) {
  const sum = cents(amount);
  return parts.map((p, i) => ({ ...p, amount: (Math.floor(sum / parts.length) + Number(i < sum % parts.length)) / 100 }));
}

const namedRoles = { client: "Заказчик", executor: "Исполнитель", person: "Получатель" };
const normalizeName = name => (name || "").trim().toLocaleLowerCase("ru");

export function recipientKey(part) {
  return part.userId || (part.recipientType ? "name:" + normalizeName(part.recipientName) : "");
}

export function recipientOptions(form, profile, members) {
  const people = new Map();
  const add = (part, label) => {
    const key = recipientKey(part);
    if (key && key !== "name:" && !people.has(key)) people.set(key, { part, label });
  };
  const named = (recipientType, name, clientId) => {
    if (!name?.trim()) return;
    const recipientName = name.trim();
    add({ recipientType, recipientName, ...(clientId ? { clientId } : {}) }, namedRoles[recipientType] + " · " + recipientName);
  };
  add({ userId: profile.id }, "Я · " + (profile.name || profile.email));
  named("client", form.client, form.clientId);
  for (const ex of form.executors || []) {
    if (ex.userId) add({userId: ex.userId}, "Исполнитель · " + ex.name);
    else named("executor", ex.name);
  }
  for (const m of members) add({ userId: m.user_id }, m.name || m.email);
  for (const m of form.teamDraft || []) add({ userId: m.userId }, m.name);
  for (const sh of form.shares || []) {
    if (!(+sh.shareValue > 0)) continue;
    if (sh.participantUserId) add({ userId: sh.participantUserId }, sh.label);
    else if (!sh.participantClientId) named("person", sh.participantName);
  }
  return people;
}

export function extraError(pay) {
  if (!cents(pay.amount)) return "Введите положительную сумму до копеек";
  if (!pay.paidOn) return "Укажите дату доплаты";
  const ids = new Set(pay.parts.map(recipientKey));
  if (!pay.parts.length || ids.has("")) return "Выберите получателя";
  const clients = new Set();
  for (const p of pay.parts) {
    if (p.userId) {
      if (p.recipientType || p.recipientName || p.clientId) return "Выберите одного получателя";
      continue;
    }
    if (!Object.hasOwn(namedRoles, p.recipientType) || !p.recipientName?.trim()) return "Укажите имя получателя";
    if (p.recipientName.trim().length > 200) return "Имя получателя длиннее 200 символов";
    if (p.clientId && clients.has(p.clientId)) return "Заказчик указан дважды";
    if (p.clientId) clients.add(p.clientId);
  }
  if (ids.size !== pay.parts.length) return "Получатель указан дважды";
  if (pay.parts.some(p => !cents(p.amount))) return "Укажите положительную сумму каждому получателю";
  const diff = cents(pay.amount) - pay.parts.reduce((sum, p) => sum + cents(p.amount), 0);
  return diff ? (diff > 0 ? "Осталось распределить " : "Превышение на ") + formatExtra(Math.abs(diff) / 100) : "";
}

export function groupExtras(rows, count) {
  if (!Array.isArray(rows) || rows.length !== count) throw new Error("Не удалось загрузить все доплаты");
  const groups = new Map();
  for (const row of rows) {
    const { payment_id: id, kind, paid_on: paidOn, note, recipient_id: userId, amount } = row;
    if (!groups.has(id)) groups.set(id, { id, kind, paidOn, note, amount: 0, parts: [] });
    const pay = groups.get(id);
    if (userId) pay.parts.push({ userId, amount });
    else {
      if (!row.recipient_name || !row.recipient_type) throw new Error("Не удалось определить получателя доплаты");
      pay.parts.push({ recipientType: row.recipient_type, recipientName: row.recipient_name, amount,
        ...(row.recipient_client_id ? { clientId: row.recipient_client_id } : {}) });
    }
    pay.amount = (cents(pay.amount) + cents(amount)) / 100;
  }
  return [...groups.values()].sort((a, b) => a.paidOn.localeCompare(b.paidOn));
}

export function readEmbeddedExtras(row) {
  return groupExtras(row.project_extras, row.extra_count?.[0]?.count);
}

export async function fetchExtras(client, id) {
  const { data, error, count } = await client.from("project_extras")
    .select(extraFields, { count: "exact" }).eq("project_id", id);
  if (error) throw error;
  return groupExtras(data, count);
}

export async function saveExtras(client, id, extras, previous) {
  const issue = extras.map(extraError).find(Boolean);
  if (issue) throw new Error(issue);
  const expected = previous.flatMap(pay => pay.parts.map(p => ({
    payment_id: pay.id, kind: pay.kind,
    ...(p.userId ? { recipient_id: p.userId } : {
      recipient_type: p.recipientType, recipient_name: p.recipientName,
      ...(p.clientId ? { recipient_client_id: p.clientId } : {}),
    }),
    paid_on: pay.paidOn, note: pay.note, amount: Number(p.amount),
  })));
  const { data, error } = await client.rpc("set_project_extras", {
    p_project_id: id, p_rows: extras, p_expected: expected,
  });
  if (error) throw error;
  return groupExtras(data, extras.reduce((n, pay) => n + pay.parts.length, 0));
}

export async function fetchExternalExtras(client) {
  const { data, error } = await client.rpc("my_external_extras");
  if (error || !Array.isArray(data)) throw error || new Error("Не удалось загрузить личные доплаты");
  return data;
}

// В личные показатели попадает ровно назначенная сумма, в том числе без договора.
export function personalExtras(extras, viewerId) {
  if (!viewerId) return [];
  return (extras || []).flatMap(pay => {
    const part = pay.parts.find(p => p.userId === viewerId);
    return part ? [{ id: pay.id, kind: pay.kind, paidOn: pay.paidOn, amount: Number(part.amount) }] : [];
  });
}

export function extraTotals(items) {
  const amounts = { agency: 0, other: 0 };
  for (const item of items) amounts[item.kind] += cents(item.amount);
  return { agency: amounts.agency / 100, other: amounts.other / 100, total: (amounts.agency + amounts.other) / 100 };
}

export function extraIncome(projects, viewerId, month = "", external = null) {
  // RPC охватывает все чужие проекты, включая закрытые. Не считаем видимые повторно.
  const local = projects.filter(p => p.stage !== "Архив" && (!external || p.ownerId === viewerId))
    .flatMap(p => personalExtras(p.extras, viewerId));
  return local.concat(external || []).filter(pay => pay.paidOn.startsWith(month));
}
