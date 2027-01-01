// From the native Kitten Space Agency Mac port (src/game/hooks/Hooks.cs, v6067.1, commit 7fb19cd; MIT, see LICENSE-ksa-macos-port.txt).
using System;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;
using HarmonyLib;

namespace MgtOrbit;

// Why a patch can't apply: its target or the code it changes isn't what it expects
public class Skip(string message) : Exception(message)
{
    // The Skip behind an exception (Harmony and type initializers wrap it), or null
    public static Skip? In(Exception? e)
    {
        for (; e != null; e = e.InnerException)
            if (e is Skip skip)
                return skip;
        return null;
    }
}

// Lookups that throw Skip instead of returning null
public static class Find
{
    public static MethodInfo Method(Type type, string name, params Type[] parameters) =>
        AccessTools.Method(type, name, parameters.Length > 0 ? parameters : null) ??
        throw new Skip($"{type.Name}.{name} not found");

    public static ConstructorInfo Constructor(Type type, params Type[] parameters) =>
        AccessTools.Constructor(type, parameters.Length > 0 ? parameters : null) ??
        throw new Skip($"{type.Name}'s constructor not found");

    public static MethodInfo Getter(Type type, string name) =>
        AccessTools.PropertyGetter(type, name) ?? throw new Skip($"{type.Name}.{name} not found");

    public static MethodInfo Setter(Type type, string name) =>
        AccessTools.PropertySetter(type, name) ?? throw new Skip($"{type.Name}.{name} not found");

    public static FieldInfo Field(Type type, string name) =>
        AccessTools.Field(type, name) ?? throw new Skip($"{type.Name}.{name} not found");

    // A field of this type: code that reads it by reflection casts it
    public static FieldInfo Field(Type type, string name, Type of) =>
        Field(type, name) is var field && field.FieldType == of ? field : throw new Skip($"{type.Name}.{name} not a {of.Name}");

    // The index of the one instruction that matches, from start on
    public static int Once(List<CodeInstruction> code, Func<CodeInstruction, bool> match, string what, int start = 0)
    {
        int found = -1;
        for (int i = start; i < code.Count; i++)
        {
            if (!match(code[i]))
                continue;
            if (found >= 0)
                throw new Skip($"{what} found more than once");
            found = i;
        }
        return found >= 0 ? found : throw new Skip($"{what} not found");
    }

    // The index of the first instruction from start on that matches
    public static int Next(List<CodeInstruction> code, Func<CodeInstruction, bool> match, string what, int start)
    {
        for (int i = start; i < code.Count; i++)
            if (match(code[i]))
                return i;
        throw new Skip($"{what} not found");
    }
}

// Changes to a method's code that more than one patch makes
public static class Il
{
    // The step's vehicle: the local the List<VehicleUpdateState> item read last before the call is stored in
    public static int StepVehicle(List<CodeInstruction> code, int call)
    {
        var item = AccessTools.Method(typeof(List<KSA.VehicleUpdateState>), "get_Item");
        int at = code.FindLastIndex(call, c => c.Calls(item));
        if (at < 0 || !code[at + 1].IsStloc())
            throw new Skip("the step's vehicle not found");
        return code[at + 1].LocalIndex();
    }

    // The call becomes a call of to, with these arguments after the call's own; a jump to the call lands on the first of
    // them
    public static void SwapCall(List<CodeInstruction> code, int call, MethodInfo to, params CodeInstruction[] arguments)
    {
        arguments[0].MoveLabelsFrom(code[call]).MoveBlocksFrom(code[call]);
        code[call].opcode = OpCodes.Call;
        code[call].operand = to;
        code.InsertRange(call, arguments);
    }
}
