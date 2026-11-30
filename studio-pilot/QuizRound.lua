-- Reusable Roblox Studio ModuleScript. No private lesson content, asset IDs,
-- networking, persistence, or device changes. Require this module, then pass
-- a list of phases, where each phase is a nonempty array of expected actions.
-- Example: local r=QuizRound.new({{"touch","read"},{"play"},{"choose"}})
-- r:accept("touch") advances; r:accept("bad") leaves progress untouched.
local QuizRound={}
QuizRound.__index=QuizRound
function QuizRound.new(phases)
    assert(type(phases)=="table" and #phases>0,"Phases required")
    local rules={}
    for i,phase in ipairs(phases) do
        assert(type(phase)=="table" and #phase>0,"Empty phase")
        rules[i]={}
        for j,expected in ipairs(phase) do
            assert(type(expected)=="string" and expected~="","Invalid expected action")
            rules[i][j]=expected
        end
    end
    return setmetatable({rules=rules,phase=1,index=1,finished=false},QuizRound)
end
function QuizRound:accept(action)
    if self.finished or action~=self.rules[self.phase][self.index] then return false end
    self.index=self.index+1
    if self.index>#self.rules[self.phase] then
        self.index=1
        self.phase=self.phase+1
        self.finished=self.phase>#self.rules
    end
    return true
end
function QuizRound:reset()
    self.phase,self.index,self.finished=1,1,false
end
return QuizRound
