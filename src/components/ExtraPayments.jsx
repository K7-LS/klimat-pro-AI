import { useEffect, useState } from "react";
import { Trash2, X } from "lucide-react";
import { extraKinds, extraError, extraTotals, formatExtra, recipientKey, recipientOptions, splitEvenly } from "../lib/projectExtras";

const row = { display: "flex", flexWrap: "wrap", alignItems: "center", gap: 8 };
const muted = { color: "var(--text-secondary)", fontSize: 12 };
const gold = { color: "#e8c860", fontWeight: 600 };

export function ExtraSummary({ totals, paid }) {
  if (!totals.total) return null;
  return <div style={{ ...row, ...muted, marginTop: 6 }}>
    {Object.entries(extraKinds).map(([key, title]) => totals[key] > 0 &&
      <span key={key}>{title} · {formatExtra(totals[key])}</span>)}
    <b style={{color:"#6ee7a8"}}>{paid == null ? "Мои доплаты" : "Всего получено"} · {formatExtra((paid || 0) + totals.total)}</b>
  </div>;
}

export default function ExtraPayments({ form, owner, profile, onChange, loadMembers, client, today, input, button }) {
  const [members, setMembers] = useState([]);
  const [failed, setFailed] = useState(false);
  const [attempt, retry] = useState(0);
  useEffect(() => {
    if (!form.id || !owner) return;
    let active = true;
    loadMembers(client, form.id).then(result => {
      if (active) { setMembers(result); setFailed(false); }
    }).catch(() => { if (active) setFailed(true); });
    return () => { active = false; };
  }, [form.id, owner, client, loadMembers, attempt]);

  const people = recipientOptions(form, profile, members);
  const items = form.extras || [];
  const update = (id, patch) => onChange(items.map(item => item.id === id ? { ...item, ...patch } : item));
  const field = { ...input, minWidth: 110, flex: "1 1 124px" };
  const paid = form.payments.reduce((sum, p) => sum + (+p.amount || 0), 0);
  if (!owner && !items.length) return null;
  return <section aria-label="Доплаты" style={{ padding: 14, marginBottom: 14, borderRadius: 10, border: "1px solid rgba(212,175,55,.22)" }}>
    <div style={{ ...row, justifyContent: "space-between" }}>
      <strong style={gold}>{owner ? "Доплаты" : "Мои доплаты"}</strong>
      {owner && <button type="button" className={button} onClick={() => onChange([...items, {
        id: crypto.randomUUID(), kind: "agency", amount: "", paidOn: today, note: "",
        parts: [{ userId: profile.id, amount: "" }],
      }])}>+ Доплата</button>}
    </div>
    <div style={muted}>Доплаты не уменьшают остаток по договору.</div>
    {failed && <div role="alert" style={muted}>Команда не загрузилась. <button type="button" className={button} onClick={() => retry(n => n + 1)}>Повторить</button></div>}
    {items.map(pay => {
      const { id, parts } = pay;
      const split = parts.length > 1;
      const issue = extraError(pay);
      const changePart = (index, patch) => update(id, { parts: parts.map((p, i) => i === index ? { ...p, ...patch } : p) });
      const choose = (index, key) => {
        const recipient = key === "manual" ? { recipientType: "person", recipientName: "" } : people.get(key)?.part;
        if (recipient) update(id, { parts: parts.map((p, i) => i === index ? { ...recipient, amount: p.amount } : p) });
      };
      const removePart = index => {
        const rest = parts.filter((_, i) => i !== index);
        update(id, { parts: rest.length === 1 ? [{ ...rest[0], amount: pay.amount }] : rest });
      };
      if (!owner) return <p key={id} style={muted}>{pay.paidOn} · {extraKinds[pay.kind]} · {formatExtra(pay.amount)}</p>;
      return <div key={id} style={{ borderTop:"1px solid #ffffff18", marginTop: 12, paddingTop: 12 }}>
        <div style={row}>
          <select aria-label="Вид доплаты" style={field} value={pay.kind} onChange={e => update(id, { kind: e.target.value })}>
            {Object.entries(extraKinds).map(([k, title]) => <option key={k} value={k}>{title}</option>)}
          </select>
          <input aria-label="Дата доплаты" type="date" style={field} value={pay.paidOn} onChange={e => update(id, { paidOn: e.target.value })} />
          <input aria-label="Сумма доплаты" type="number" step="0.01" min="0.01" style={field} placeholder="Сумма ₽" value={pay.amount}
            onChange={e => update(id, { amount: e.target.value, parts: split ? parts : [{ ...parts[0], amount: e.target.value }] })} />
          <input aria-label="Заметка о доплате" style={field} placeholder="За что" value={pay.note} onChange={e => update(id, { note: e.target.value })} />
          <button type="button" aria-label="Удалить доплату" className={button} onClick={() => onChange(items.filter(x => x.id !== id))}><Trash2 size={15}/></button>
        </div>
        {parts.map((p, index) => {
          const key = recipientKey(p);
          const manual = p.recipientType === "person";
          const current = people.get(key)?.part;
          const historical = key && !manual && (!current || p.clientId !== current.clientId || p.recipientType !== current.recipientType);
          return <div key={index} style={{ ...row, marginTop: 8 }}>
          <span style={muted}>Получатель {split ? index + 1 : ""}</span>
          <select aria-label={"Получатель " + (index + 1)} style={field}
            value={manual ? "manual" : historical ? "saved" : key} onChange={e => choose(index, e.target.value)}>
            <option value="" disabled>Выберите получателя</option>
            {historical && <option value="saved">{p.recipientName || ("Вне списка · " + p.userId.slice(0,8))}</option>}
            {[...people].map(([value, option]) => <option key={value} value={value}
              disabled={parts.some((x, i) => i !== index && recipientKey(x) === value)}>{option.label}</option>)}
            <option value="manual">Ввести имя вручную…</option>
          </select>
          {manual && <input aria-label={"Имя получателя " + (index + 1)} style={field} maxLength={200}
            placeholder="Имя получателя" value={p.recipientName} onChange={e => changePart(index, { recipientName: e.target.value })} />}
          {split && <>
            <input aria-label={"Сумма получателя " + (index + 1)} type="number" step="0.01" min="0.01" style={field} value={p.amount}
              placeholder="Часть ₽" onChange={e => changePart(index, { amount: e.target.value })} />
            <button type="button" aria-label="Убрать получателя" className={button} onClick={() => removePart(index)}><X size={15}/></button>
          </>}
          </div>;
        })}
        <div style={{ ...row, marginTop: 8 }}>
          <button type="button" className={button} onClick={() => update(id, { parts: [...parts, {userId:"", amount:""}] })}>
            {split ? "+ Получатель" : "Разделить"}
          </button>
          {split && <button type="button" className={button} onClick={() => update(id, { parts: splitEvenly(pay.amount, parts) })}>Поровну</button>}
          <span role="status" style={{ ...muted, color:issue ? "#f8a3a3" : "#6ee7a8" }}>{issue || "Распределено · " + formatExtra(pay.amount)}</span>
        </div>
        {parts.some(p => p.recipientType) && <div style={{ ...muted, marginTop: 6 }}>
          Получатели без аккаунта и заказчик учитываются только в этой карточке. Доступ к финансам им не выдаётся.
        </div>}
      </div>;
    })}
    {owner && <ExtraSummary totals={extraTotals(items)} paid={paid} />}
  </section>;
}
