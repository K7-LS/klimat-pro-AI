import { describe, it, expect, vi } from "vitest";
import { extraError, splitEvenly, groupExtras, fetchExtras, saveExtras, personalExtras, extraTotals } from "./projectExtras";
import { loadPersonalReport } from "./personalReport";
import { selectionTotals, myProjectIncomeForMonth, projectIncomeTxs } from "./dashboardMetrics";

const row = { payment_id:"p", recipient_id:"owner", amount:10000.01, kind:"agency", paid_on:"2026-12-01", note:"Агентские" };
const rows = [row, {...row, recipient_id:"member", amount:5000}, {...row, payment_id:"q", kind:"other", amount:5000}];
const extras = groupExtras(rows, 3);
const project = { id:"a", name:"A", ownerId:"owner", contractSum:100000, paidAmount:70000, extras };
const query = result => ({ from: () => ({select: () => ({eq: () => result, in: () => result})}) });

describe("доплаты", () => {
  it("делит сумму до копейки и не принимает неполную или повторную долю", () => {
    const pay = extras[0];
    const parts = splitEvenly("15000.01", pay.parts);
    expect(parts.map(p => p.amount)).toEqual([7500.01,7500]);
    expect(extraError({...pay, parts})).toBe("");
    expect(extraError({...pay, amount:15001})).toContain("Осталось");
    expect(extraError({...pay, amount:15000})).toContain("Превышение");
    expect(extraError({...pay, parts:[parts[1],parts[1]]})).toContain("дважды");
    for (const amount of [-1,0,"0.009","",Infinity]) expect(extraError({...pay, amount})).toBeTruthy();
  });

  it("суммирует один раз, не уменьшает долг и разделяет категории", () => {
    expect(extraTotals(extras)).toEqual({agency:15000.01,other:5000,total:20000.01});
    expect(extraTotals(personalExtras(extras,"owner")).total).toBe(15000.01);
    expect(selectionTotals([project],{},"owner")).toMatchObject({received:85000.01, remaining:30000, contract:100000});
    expect(selectionTotals([project],{},"member")).toMatchObject({received:5000, remaining:0});
    expect(selectionTotals([project],{},"none").received).toBe(0);
    const payments = {a:[{amount:70000,paidOn:"2026-12-01"}]};
    expect(myProjectIncomeForMonth(payments,[project],{},"owner","2026-12")).toBe(85000.01);
    expect(myProjectIncomeForMonth(payments,[project],{},"member","2026-11")).toBe(0);
    expect(projectIncomeTxs(payments,[project],{},"owner").map(t=>t.amount)).toEqual([70000,10000.01,5000]);
    expect(projectIncomeTxs({},[{...project,contractSum:0}],{},"member")).toEqual([{type:"income",date:row.paid_on,amount:5000,category:"Агентские"}]);
    expect(projectIncomeTxs({},[{...project,stage:"Архив"}],{},"owner")).toEqual([]);
  });

  it("получает личную сумму по закрытому объекту без дубля по открытому", () => {
    const external = [{amount:5000, kind:"agency", paidOn:"2026-12-01"}, {amount:100, kind:"other", paidOn:"2026-12-02"}];
    expect(myProjectIncomeForMonth({},[project],{},"member","2026-12",external)).toBe(5100);
    expect(projectIncomeTxs({},[project],{},"member",external).map(x => x.amount)).toEqual([5000,100]);
    expect(projectIncomeTxs({},[project],{},"owner",[]).map(x => x.amount)).toEqual([10000.01,5000]);
  });

  it("в отчёте только мои части, с договором и без него", async () => {
    const data = [{id:"a", project_shares:[], share_count:[{count:0}], paid_amount:70000, contract_sum:100000,
      owner_id:"owner", project_extras:rows, extra_count:[{count:3}]}];
    const [mine] = await loadPersonalReport(query({data}), ["a"],"owner");
    expect(mine).toMatchObject({received:70000, remaining:30000});
    expect(mine.extras.map(e=>e.amount)).toEqual([10000.01,5000]);
    const [member] = await loadPersonalReport(query({data}), ["a"],"member");
    expect(member.extras).toEqual([{id:"p",amount:5000,paidOn:row.paid_on,kind:"agency"}]);
    data[0].extra_count = [{count:4}];
    await expect(loadPersonalReport(query({data}), ["a"],"owner")).rejects.toThrow("доплаты");
  });

  it("не заменяет данные при отказе загрузки или ошибке в суммах", async () => {
    await expect(fetchExtras(query({data:rows,count:4}),"a")).rejects.toThrow();
    await expect(fetchExtras(query({error:new Error("offline")}),"a")).rejects.toThrow("offline");
    const rpc = vi.fn().mockResolvedValueOnce({error:new Error("denied")}).mockResolvedValue({error:null,data:[]});
    await expect(saveExtras({rpc},"a",[{...extras[0],amount:1}],extras)).rejects.toThrow();
    expect(rpc).not.toHaveBeenCalled();
    await expect(saveExtras({rpc},"a",[],extras)).rejects.toThrow("denied");
    await saveExtras({rpc},"a",[],extras);
    expect(rpc.mock.calls[0]).toEqual(rpc.mock.calls[1]);
    expect(rpc).toHaveBeenCalledWith("set_project_extras",{p_project_id:"a",p_expected:rows,p_rows:[]});
  });
});
