// Run with: node --test test/payroll.test.js   (reads the payroll arithmetic straight from index.html)
const {test}=require("node:test"),assert=require("node:assert"),fs=require("fs"),path=require("path");
const html=fs.readFileSync(path.join(__dirname,"..","index.html"),"utf8");
const pick=(a,b)=>html.slice(html.indexOf(a),html.indexOf(b,html.indexOf(a)));
const Calc=new Function(pick("const pad=","const DOW=")+pick("const byCode=","/* ================================================================= server calls")+"return Calc")();

const HOL="أجازة رسمية",ST=[{code:"W",kind:"work"},{code:"L",kind:"leave"},{code:"A",kind:"absent"},{code:"O",kind:"off"}];
const close=(a,b,m)=>assert.ok(Math.abs(a-b)<1e-6,`${m||"value"}: ${a} should be ${b}`);
// salary 1920, 192 standard hours: 10 per hour; overtime 12.5 per hour
function pay(days,{holKind="leave",hoursPay="1"}={}){
  const entries=days.map(([status,i="",o=""],n)=>({emp_id:1,date:`2026-01-${String(n+1).padStart(2,"0")}`,status,time_in:i,time_out:o}));
  return Calc.payroll({entries,employees:[{id:1,name:"E",active:1,salary:1920,health:0}],pay_history:[],adjustments:[]},
    {day_hours:"9",std_hours:"192",ot_mult:"1.25",cycle_start_day:"1",hours_pay:hoursPay},[...ST,{code:HOL,kind:holKind}],"2026-01").rows[0];
}
const work=n=>Array(n).fill(["W","08:00","17:00"]);

test("hours worked on an official holiday count twice, in their own total, without overtime",()=>{
  for(const holKind of["leave","off","work"]){
    const r=pay([[HOL,"08:00","19:00"]],{holKind});            // 11 h
    close(r.holiday,22,"holiday");close(r.overtime,0,"overtime");close(r.hours,0,"worked");close(r.leave_credit,0,"leave");
    close(r.regular,22,"regular");close(r.net,220,"net");
  }
});
test("holiday hours are added after overtime is taken out of the worked hours",()=>{
  const r=pay([...work(9),["W","08:00","19:00"],[HOL,"08:00","17:00"]]); // 81 + 11 (2 overtime) + holiday 9x2
  close(r.hours,92);close(r.overtime,2);close(r.holiday,18);close(r.regular,108);close(r.net,1080+25);
});
test("holiday hours that pass the standard month are paid at the normal rate, not as overtime",()=>{
  const r=pay([...work(21),[HOL,"08:00","17:00"]]);             // 189 + 18 = 207
  close(r.overtime,0);close(r.basic,2070);close(r.net,2070);
});
test("only ordinary hours above the standard month become overtime",()=>{
  const r=pay([...work(22),[HOL,"08:00","17:00"]]);             // 198 ordinary (6 extra) + 18
  close(r.overtime,6);close(r.net,1920+6*12.5+180);
});
test("absent days are not deducted twice when holiday hours fill the month",()=>{
  const r=pay([...work(21),["A"],[HOL,"08:00","17:00"]]);
  close(r.absence_deduction,0);close(r.net,2070);
});
test("an official holiday without times stays a paid standard day",()=>{
  const r=pay([...work(1),[HOL]]);
  close(r.holiday,0);close(r.leave_credit,9);close(r.net,180);
});
test("a month with holiday work only is not treated as a month without work",()=>{
  assert.strictEqual(pay([[HOL,"08:00","12:00"]]).zero_hours,false);
});
test("with fixed salary, only the part of the doubled hours above the day already in the salary is added",()=>{
  const r=pay([...work(5),[HOL,"08:00","17:00"]],{hoursPay:"0"});
  close(r.overtime,0);close(r.net,1920+90);
});
test("other statuses keep their rules",()=>{
  const r=pay([...work(2),["O","08:00","12:00"],["L","08:00","12:00"]]);
  close(r.hours,22);close(r.overtime,4);close(r.holiday,0);close(r.leave_credit,9);close(r.net,270+50);
});
