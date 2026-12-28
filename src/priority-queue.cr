require "bisect/helper"

# A list that keeps its items sorted. Of equal items, the one added last comes first.
#
# It wraps an `Array` rather than inheriting from it: with a subclass, the compiler treats
# every array of a program as one that may be of the subclass. That slows down all of them,
# and makes Crystal 1.22 fail to compile some larger programs.
#
# ```
# queue = PriorityQueue(Int32).new
# queue.push(3, 1, 2)
# queue.to_a # => [1, 2, 3]
# ```
class PriorityQueue(T)
  include Indexable(T)
  include Bisect::Helper

  @items = [] of T

  # Returns the number of items.
  def size : Int32
    @items.size
  end

  # :nodoc:
  def unsafe_fetch(index : Int) : T
    @items.unsafe_fetch(index)
  end

  # :nodoc:
  #
  # For `Bisect`, which finds the index.
  def insert(index : Int, item : T) : self
    @items.insert(index, item)
    self
  end

  # Adds *item* before the items that aren't smaller.
  def push(item : T) : self
    insort_left(item)
    self
  end

  # Adds all *items*.
  def push(*items : T) : self
    concat(items)
  end

  # Adds *item* before the items that aren't smaller.
  def <<(item : T) : self
    push(item)
  end

  # Adds all *items*.
  def concat(items : Enumerable(T)) : self
    items.each { |item| push(item) }
    self
  end

  # Removes all items equal to *item*. Returns the last of them, or `nil` if there were none.
  def delete(item : T) : T?
    @items.delete(item)
  end

  # Removes all items.
  def clear : self
    @items.clear
    self
  end
end
