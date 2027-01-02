// Run with: node --test test/payroll.test.js   (reads the payroll arithmetic straight from index.html)
const {test}=require("node:test"),assert=require("node:assert"),fs=require("fs"),path=require("path");
const html=fs.readFileSync(path.join(__dirname,"..","index.html"),"utf8");
const pick=(a,b)=>html.slice(html.indexOf(a),html.indexOf(b,html.indexOf(a)));
const Calc=new Function(pick("const pad=","const DOW=")+pick("const byCode=","/* ================================================================= server calls")+"return Calc")();

const HOL="أجازة رسمية",WORK="عمل",ST=[{code:WORK,kind:"work"},{code:"إذن",kind:"work"},{code:"عمل من المنزل",kind:"work"},{code:"W",kind:"work"},{code:"L",kind:"leave"},{code:"A",kind:"absent"},{code:"O",kind:"off"}];
const close=(a,b,m)=>assert.ok(Math.abs(a-b)<1e-6,`${m||"value"}: ${a} should be ${b}`);
// salary 1920, 192 standard hours: 10 per hour; overtime 12.5 per hour
function pay(days,{holKind="leave",hoursPay="1",month="2027-02"}={}){
  const entries=days.map(([status,i="",o=""],n)=>({emp_id:1,date:`${month}-${String(n+1).padStart(2,"0")}`,status,time_in:i,time_out:o}));
  return Calc.payroll({entries,employees:[{id:1,name:"E",active:1,salary:1920,health:0}],pay_history:[],adjustments:[]},
    {day_hours:"9",std_hours:"192",ot_mult:"1.25",cycle_start_day:"1",hours_pay:hoursPay},[...ST,{code:HOL,kind:holKind}],month).rows[0];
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

// ---- arriving after 09:15: the time since 09:00 is taken off twice
test("arriving at 09:30 takes one hour off the regular hours and leaves the worked hours as recorded",()=>{
  const r=pay([[WORK,"09:30","18:30"]]);
  close(r.hours,9);close(r.late,1);close(r.regular,8);close(r.net,80);
});
test("arriving at 09:16 counts the whole 16 minutes, twice",()=>{
  close(pay([[WORK,"09:16","18:16"]]).late,32/60);
});
test("arriving at 09:15 or earlier is not late",()=>{
  close(pay([[WORK,"09:15","18:15"],[WORK,"08:00","17:00"]]).late,0);
});
test("overtime of a late day is kept; the deduction is at the normal rate",()=>{
  const r=pay([[WORK,"09:45","20:45"]]);                        // 11 h, 2 overtime, 45 min late
  close(r.overtime,2);close(r.late,1.5);close(r.net,75+25);
});
test("the deduction never exceeds the day's regular hours",()=>{
  const r=pay([[WORK,"14:00","17:00"],[WORK,"08:00","17:00"]]);
  close(r.late,3);close(r.net,90);
});
test("permission, work from home, holidays and days off have no late deduction",()=>{
  close(pay([["إذن","11:00","18:00"],["عمل من المنزل","11:00","18:00"],[HOL,"11:00","18:00"],["O","11:00","18:00"]]).late,0);
});
test("late arrival is deducted from Sunday to Thursday, never on Friday or Saturday",()=>{
  const late=date=>Calc.dayCalc("work","10:00","19:00",9,WORK,date).late;
  // 3 January 2027 is a Sunday
  assert.deepStrictEqual(["03","04","05","06","07","08","09"].map(d=>late("2027-01-"+d)),[2,2,2,2,2,0,0]);
});
test("days before the January 2027 payroll month are not touched",()=>{
  close(pay([[WORK,"10:15","18:00"]],{month:"2026-11"}).late,0);
});
test("with fixed salary the late time is deducted from the salary",()=>{
  close(pay([[WORK,"09:30","18:30"]],{hoursPay:"0"}).net,1920-10);
});
test("a full standard month loses only the late time",()=>{
  const r=pay([...Array(20).fill([WORK,"08:00","17:00"]),[WORK,"09:30","18:30"],[WORK,"08:00","11:00"]]); // 192 worked
  close(r.regular,191);close(r.net,1910);
});
