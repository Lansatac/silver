# Proposal: shared fields on a sum

**Status: built, with open questions.** A sum can state fields that every member provides: a marker gives them as constants written at the sum, and a product member has them as fields of its own. What's built is in [User types](../language/user-types.md#shared-fields); what follows is what's left open.

## Open questions

- What an enum has beyond data, for a sum whose members are all markers: ordering by declaration order, a list of the members, and a member's position. These are for [deriving](attributes.md), not new syntax here.
- The way back from a shared field's value to a member, as `262` to `KeyRight`. It would be asked for on a field, need that field's values to be distinct, and give an option.
- Crossing to C as a shared field's value, so a native takes a `KeyboardKey` where C takes an `int`, and what a native that returns one gives when C returns a value no member has.
- Flags, where values combine: a product over an integer with constants and operator functions (`type ConfigFlags(bits: CUInt)`, `val flagVsyncHint: ConfigFlags = ConfigFlags(64)`, `opOr`) is the expected shape, and needs only constants of constructed types.
- A member backed by a whole value of another type, as `Ceres = Asteroid(9.4e20, 4.7e5, "rock")`, with the shared fields taken from it. It makes the member an `Asteroid` as well as a `Planet`, which is where extension types and inheritance begin, so it's left out. `Ceres(ceres.mass, ceres.radius)`, from a constant `ceres`, works today and carries only what the shared fields name.
- A named constant as a pattern, as `match p { origin => ... }`, which [User types](../language/user-types.md#open-questions) already lists.
- Whether an interface should be able to ask for a field, for the open form of "anything with a mass and a radius". Shared fields are closed and about one sum's members.
- Shared fields on a generic sum.
- A shared field whose type holds its own sum or one of its members, as `type Step(next: Step?) = Last(None) | First(Some(Last))`. The markers would end it, but it's refused for now.
