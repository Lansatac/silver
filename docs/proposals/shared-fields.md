# Proposal: shared fields on a sum

**Status: decided in outline; shared fields on a sum whose members are all markers are built, and product members that provide them aren't.** A sum can state fields that every member provides. A marker provides them as constants written at the sum, which makes a sum of markers an enum whose members carry data: that part is in [User types](../language/user-types.md#shared-fields). A product member provides them by having fields of those names and types. Silver gets no separate `enum`.

## Product members

A product member provides the shared fields by having them:

```silver
type Asteroid(mass: Float, radius: Float, composition: String)

type Planet(mass: Float, radius: Float) =
    Earth(5.97e24, 6.37e6) | Mars(6.42e23, 3.39e6) | :Asteroid

def density(p: Planet): Float => p.mass / volume(p.radius)

density(Earth)                               // the member's constants
density(Asteroid(9.4e20, 4.7e5, "rock"))     // the value's own fields
```

- A member that's a product, declared inline or referenced with `:`, must have a field of each shared field's name and type. One that doesn't is an error where the sum is declared.
- An inline product member declares the shared fields itself, as `Comet(mass: Float, radius: Float, tail: Float)`. The sum's field list never adds a field to a member: it only checks them.
- A member's other fields are reached by matching it, as in any sum.
- A shared field can't be assigned through a value of the sum.

Today a product member of a sum with shared fields is an error that says a member there is a marker with its values.

## Details

- Every member of a sum with shared fields is a marker written with its values, or a product with the fields. A bare marker, a marker type referenced with `:`, and a member that isn't a product, as `:Int?` or another sum, are errors.
- A shared field's type and a product member's field's type are the same type, with no promotion between them.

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

## Order of work

1. Constants of constructed types (built).
2. Shared fields on a sum whose members are all markers (built).
3. Product members that provide the shared fields.

The second was built with the field list as a requirement on every member, so the third adds a kind of member and changes nothing.
