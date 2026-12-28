require "../src/garnet-ecs"

private record Job, priority : Int32, name : String do
  include Comparable(Job)

  def <=>(other : Job)
    priority <=> other.priority
  end
end

describe PriorityQueue do
  it "keeps items sorted, the latest of equal ones first" do
    queue = PriorityQueue(Job).new
    queue << Job.new(2, "a")
    queue.push(Job.new(3, "b"), Job.new(1, "c"), Job.new(2, "d"))
    queue.map(&.name).should eq(["c", "d", "a", "b"])
    queue[0].name.should eq("c")
  end

  it "adds, deletes and clears items" do
    queue = PriorityQueue(Int32).new.concat([3, 1, 2, 2])
    queue.to_a.should eq([1, 2, 2, 3])
    queue.delete(2).should eq(2)
    queue.delete(9).should be_nil
    queue.to_a.should eq([1, 3])
    queue.clear.empty?.should be_true
  end

  it "leaves arrays of the same type alone" do
    {{ Array(Int32).all_subclasses.size }}.should eq(0)
  end
end
